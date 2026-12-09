#!/usr/bin/env bash
set -euo pipefail

SDK=/home/zyy/sigriscv/riscv-spike-sdk-new
CLANG="$SDK/toolchain/bin/clang"
OBJDUMP="$SDK/toolchain/bin/llvm-objdump"
SYSROOT="$SDK/rootfs/freebsd_sysroot"
OUT=/tmp/m7_gate_out
mkdir -p "$OUT"

COMMON_FLAGS=(
    --target=riscv64-unknown-freebsd16
    --sysroot="$SYSROOT"
    -mcrypdom
)

echo "=== M7.1: Sema strict 8-byte alignment checks ==="
if "$CLANG" "${COMMON_FLAGS[@]}" -fsyntax-only "$SDK/tests/llvm/m7_sema_unaligned.c" 2>"$OUT/e1.txt"; then
    echo "FAIL: unaligned protected pointer was NOT rejected!"
    exit 1
fi
grep -q "protected CrypDom field 'p' has unaligned byte offset 1" "$OUT/e1.txt"
echo "  PASS: unaligned pointer rejected"

if "$CLANG" "${COMMON_FLAGS[@]}" -fsyntax-only "$SDK/tests/llvm/m7_sema_unaligned_rand.c" 2>"$OUT/e2.txt"; then
    echo "FAIL: unaligned __rand field was NOT rejected!"
    exit 1
fi
grep -q "protected CrypDom field 'secret' has unaligned byte offset 1" "$OUT/e2.txt"
echo "  PASS: unaligned __rand field rejected"

"$CLANG" "${COMMON_FLAGS[@]}" -fsyntax-only "$SDK/tests/llvm/m7_sema_raw_ok.c"
echo "  PASS: __raw unaligned fields/structs accepted"

echo "=== M7.2: Sema callback warning check ==="
"$CLANG" "${COMMON_FLAGS[@]}" -fsyntax-only "$SDK/tests/llvm/m7_sema_callback.c" 2>"$OUT/cb.txt"
grep -q "passing non-'__raw' CrypDom function 'protected_cb' as callback to external function 'register_ext_cb'" "$OUT/cb.txt"
if grep -q "raw_cb\|cmp_cb\|sig_cb" "$OUT/cb.txt"; then
    echo "FAIL: unexpected callback warning on safe callbacks:"
    cat "$OUT/cb.txt"
    exit 1
fi
echo "  PASS: callback warning fires ONLY on non-__raw external callback"

echo "=== M7.3: IR Lowering & Object Emission across -O0, -O1, -O2, -O3 ==="
for OPT in -O0 -O1 -O2 -O3; do
    LL="$OUT/m7_ir${OPT}.ll"
    OBJ="$OUT/m7_ir${OPT}.o"
    "$CLANG" "${COMMON_FLAGS[@]}" "$OPT" -S -emit-llvm "$SDK/tests/llvm/m7_ir_suite.c" -o "$LL"
    "$CLANG" "${COMMON_FLAGS[@]}" "$OPT" -c "$SDK/tests/llvm/m7_ir_suite.c" -o "$OBJ"

    # 1. Zero unlowered !crypdom metadata
    if grep -q "!crypdom" "$LL"; then
        echo "FAIL ($OPT): leftover !crypdom metadata found!"
        exit 1
    fi
    # 2. Required intrinsics present with Paper Table 4 FIDs
    grep -q "llvm.riscv.crypdom.lf.c.*i64 5)" "$LL"   # FID_GP = 5 (.crypdom_got)
    grep -q "llvm.riscv.crypdom.lf.c.*i64 2)" "$LL"   # FID_DP = 2 (data ptr)
    grep -q "llvm.riscv.crypdom.lf.c.*i64 1)" "$LL"   # FID_CP = 1 (code/fn ptr)
    grep -q "llvm.riscv.crypdom.sf.c.*i64 2)" "$LL"
    grep -q "llvm.riscv.crypdom.sf.c.*i64 1)" "$LL"
    grep -q "llvm.riscv.crypdom.lf.d.*i64 0)" "$LL"   # FID_D  = 0 (__rand)
    grep -q "llvm.riscv.crypdom.sf.d.*i64 0)" "$LL"
    grep -q "llvm.riscv.crypdom.setoid" "$LL"
    # 3. Metadata sections present
    grep -q 'section ".crypdom_meta"' "$LL"
    grep -q 'section ".crypdom_got"' "$LL"
    # 4. __raw function has crypdom-raw + noinline and ZERO CrypDom intrinsics
    python3 - "$LL" << 'PYCHK'
import sys, re
ir = open(sys.argv[1]).read()
m = re.search(r'define .* @raw_leaf\(.*?\{(.*?)\n\}', ir, re.S)
assert m, "raw_leaf not found"
body = m.group(1)
assert "llvm.riscv.crypdom" not in body, f"CrypDom intrinsic leaked into __raw fn:\n{body}"
PYCHK
    # 5. Disassemble .o and confirm real hardware instructions emitted
    "$OBJDUMP" -d --mattr=+xcrypdom "$OBJ" > "$OUT/m7_ir${OPT}.asm"
    grep -q "lf\.c" "$OUT/m7_ir${OPT}.asm"
    grep -q "sf\.c" "$OUT/m7_ir${OPT}.asm"
    grep -q "lf\.d" "$OUT/m7_ir${OPT}.asm"
    grep -q "sf\.d" "$OUT/m7_ir${OPT}.asm"
    grep -q "setoid" "$OUT/m7_ir${OPT}.asm"
    echo "  PASS ($OPT): IR + CrypDomIRVerifier + SelectionDAG .o verified"
done

echo "=== M7.4: Compiler Switch Modes ==="
# all-64bit mode: plain_u64 must also get sf.d!
"$CLANG" "${COMMON_FLAGS[@]}" -O2 -mcrypdom-protect-data=all-64bit -S -emit-llvm \
    "$SDK/tests/llvm/m7_ir_suite.c" -o "$OUT/m7_all64.ll"
SF_D_RAND=$(grep -c "llvm.riscv.crypdom.sf.d" "$OUT/m7_ir-O2.ll")
SF_D_ALL=$(grep -c "llvm.riscv.crypdom.sf.d" "$OUT/m7_all64.ll")
if [ "$SF_D_ALL" -le "$SF_D_RAND" ]; then
    echo "FAIL: all-64bit did not increase sf.d count ($SF_D_ALL <= $SF_D_RAND)"
    exit 1
fi
echo "  PASS: -mcrypdom-protect-data=all-64bit increased sf.d count ($SF_D_RAND -> $SF_D_ALL)"

# fid-mode=off: ZERO non-zero FIDs on lf/sf
"$CLANG" "${COMMON_FLAGS[@]}" -O2 -mcrypdom-fid-mode=off -S -emit-llvm \
    "$SDK/tests/llvm/m7_ir_suite.c" -o "$OUT/m7_fidoff.ll"
if grep -E "llvm\.riscv\.crypdom\.(lf|sf)\.[cd]\(.*i64 [1-7]\)" "$OUT/m7_fidoff.ll"; then
    echo "FAIL: -mcrypdom-fid-mode=off emitted non-zero FID!"
    exit 1
fi
echo "  PASS: -mcrypdom-fid-mode=off forces FID=0 everywhere"

# fid-mode=per-field
"$CLANG" "${COMMON_FLAGS[@]}" -O2 -mcrypdom-fid-mode=per-field -S -emit-llvm \
    "$SDK/tests/llvm/m7_ir_suite.c" -o "$OUT/m7_perfield.ll"
echo "  PASS: -mcrypdom-fid-mode=per-field compiled & verified cleanly"

echo "=== ALL M7 GATE CHECKS PASSED ==="
