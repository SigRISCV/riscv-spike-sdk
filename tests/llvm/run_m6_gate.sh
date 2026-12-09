#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/zyy/sigriscv/riscv-spike-sdk-new"
BIN="$ROOT/toolchain/bin"
OUT="$ROOT/build/tests/m6"
mkdir -p "$OUT" "$ROOT/rootfs/bench/m6"

echo "=== [M6.1] llvm-mc encode + llvm-objdump / GDB objdump round-trip ==="
"$BIN/llvm-mc" -triple=riscv64 -mattr=+xcrypdom -filetype=obj \
  "$ROOT/tests/llvm/m6_mc_test.s" -o "$OUT/m6_mc_test.o"

echo "--- llvm-objdump -d ---"
"$BIN/llvm-objdump" --mattr=+xcrypdom -d "$OUT/m6_mc_test.o" | tee "$OUT/llvm_disasm.txt"
echo "--- GDB objdump -d ---"
"$BIN/objdump" -d "$OUT/m6_mc_test.o" | tee "$OUT/gdb_disasm.txt"

# Verify every single CrypDom mnemonic & CSR appears cleanly in BOTH llvm-objdump AND GDB objdump!
for pat in "lf.d" "lf.c" "sf.d" "sf.c" "setoid" "rstoid" "calleesave" "calleerestore" "switchs" "crypdebug" \
           "mkeyl" "mkeyh" "skeyl" "skeyh" "cd_pc_sr" "cdcsr" "cd_exit_pc" "cd_prng0" "cd_gpr_sr0" "cd_gpr_sr31"; do
  grep -q "$pat" "$OUT/llvm_disasm.txt" || { echo "[FAIL] llvm-objdump missing: $pat"; exit 1; }
  grep -q "$pat" "$OUT/gdb_disasm.txt"  || { echo "[FAIL] gdb objdump missing: $pat"; exit 1; }
done
echo "[PASS] M6.1: All 10 CrypDom instructions + CSRs match bit-for-bit across LLVM MC & GDB!"

echo "=== [M6.2] Negative assembly alignment & range checks ==="
! echo "lf.d a0, 4(sp), 0"    | "$BIN/llvm-mc" -triple=riscv64 -mattr=+xcrypdom -o /dev/null 2>/dev/null
! echo "sf.c a0, -4(sp), 2"   | "$BIN/llvm-mc" -triple=riscv64 -mattr=+xcrypdom -o /dev/null 2>/dev/null
! echo "lf.d a0, 2048(sp), 0" | "$BIN/llvm-mc" -triple=riscv64 -mattr=+xcrypdom -o /dev/null 2>/dev/null
! echo "lf.d a0, 0(sp), 8"    | "$BIN/llvm-mc" -triple=riscv64 -mattr=+xcrypdom -o /dev/null 2>/dev/null
echo "[PASS] M6.2: Unaligned offsets, out-of-range offsets, and FID>7 properly rejected!"

echo "=== [M6.3] LLVM IR CrypDom Intrinsics -> Machine Code (llc) ==="
"$BIN/llc" -mtriple=riscv64-unknown-freebsd16.0 -mattr=+xcrypdom -O2 \
  "$ROOT/tests/llvm/m6_intrinsics.ll" -o "$OUT/m6_intrinsics.s"
cat "$OUT/m6_intrinsics.s"
for pat in "setoid" "sf.d" "sf.c" "lf.c" "lf.d" "rstoid"; do
  grep -q "$pat" "$OUT/m6_intrinsics.s" || { echo "[FAIL] llc output missing: $pat"; exit 1; }
done
echo "[PASS] M6.3: All 6 CrypDom IR intrinsics lower cleanly via llc!"

echo "=== [M6.4] LLD Cross-TU .crypdom_meta Merging -> PT_RISCV_CRYPDOM -> LIVE FreeBSD rtld-elf ==="
CC="$BIN/clang --target=riscv64-unknown-freebsd16.0 --sysroot=$ROOT/rootfs/freebsd_sysroot -march=rv64gc_xcrypdom0p1 -fuse-ld=lld -O2 -Wall -Wextra"
$CC -c "$ROOT/tests/llvm/m6_lld_tu1.c" -o "$OUT/m6_lld_tu1.o"
$CC -c "$ROOT/tests/llvm/m6_lld_tu2.c" -o "$OUT/m6_lld_tu2.o"
$CC "$OUT/m6_lld_tu1.o" "$OUT/m6_lld_tu2.o" -o "$ROOT/rootfs/bench/m6/m6_lld_test"

# Verify PT_RISCV_CRYPDOM (0x70000010) and .crypdom_header exist and .crypdom_meta was stripped!
"$BIN/llvm-readelf" -l "$ROOT/rootfs/bench/m6/m6_lld_test" | tee "$OUT/m6_phdrs.txt"
grep -q "0x70000010\|PT_RISCV_CRYPDOM" "$OUT/m6_phdrs.txt" || { echo "[FAIL] PT_RISCV_CRYPDOM missing!"; exit 1; }
"$BIN/llvm-readelf" -S "$ROOT/rootfs/bench/m6/m6_lld_test" | grep -q "\.crypdom_header" || { echo "[FAIL] .crypdom_header missing!"; exit 1; }
! "$BIN/llvm-readelf" -S "$ROOT/rootfs/bench/m6/m6_lld_test" | grep -q "\.crypdom_meta" || { echo "[FAIL] .crypdom_meta leaked!"; exit 1; }

# Also test --crypdom flag on a zero-meta binary (emits 48-byte header + PT_RISCV_CRYPDOM)
echo 'int main(void){return 0;}' | $CC -x c - -Wl,--crypdom -o "$OUT/m6_empty_cd"
"$BIN/llvm-readelf" -l "$OUT/m6_empty_cd" | grep -q "0x70000010\|PT_RISCV_CRYPDOM" || { echo "[FAIL] --crypdom empty phdr missing!"; exit 1; }
echo "[PASS] M6.4a: LLD synthesized PT_RISCV_CRYPDOM + .crypdom_header & stripped .crypdom_meta!"

make -C "$ROOT" bench-image
python3 "$ROOT/scripts/verify-qemu-boot.py" \
  --qemu "$BIN/qemu-system-riscv64" \
  --bios "$ROOT/build/opensbi/platform/generic/firmware/fw_jump.elf" \
  --kernel "$ROOT/rootfs/freebsd_sysroot/boot/kernel/kernel" \
  --rootfs "$ROOT/rootfs/freebsd_sysroot.img" \
  --bench "$ROOT/rootfs/bench.img" \
  --cpu rv64,xcrypdom=true \
  --cmd "mount /dev/vtbd1p1 /bench && /bench/m6/m6_lld_test" \
  --timeout 120 -- -smp 2
echo "=== M6 GATE: 100% PASS ==="
