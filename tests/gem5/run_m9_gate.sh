#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG="$ROOT/toolchain/bin/clang"
LLD="$ROOT/toolchain/bin/ld.lld"
QEMU="$ROOT/toolchain/bin/qemu-system-riscv64"
GEM5="$ROOT/toolchain/bin/gem5.opt"
BM_CFG="$ROOT/repo/gem5/configs/crypdom/baremetal.py"
OUTDIR="$ROOT/build/tests/gem5"
mkdir -p "$OUTDIR"

echo "=== [M9] Building baremetal ISA suite (89 assertions) + differential test ==="
"$CLANG" -target riscv64-unknown-elf -march=rv64imafdc_zifencei_zicsr -mabi=lp64d \
  -mno-relax -nostdlib -ffreestanding -I"$ROOT/tests/baremetal" \
  -c "$ROOT/tests/baremetal/crypdom_isa_test.S" -o "$OUTDIR/crypdom_isa_test.o"
"$LLD" -T "$ROOT/tests/baremetal/link.ld" \
  "$OUTDIR/crypdom_isa_test.o" -o "$OUTDIR/crypdom_isa_test.elf"

"$CLANG" -target riscv64-unknown-elf -march=rv64imafdc_zifencei_zicsr -mabi=lp64d \
  -mno-relax -nostdlib -ffreestanding -I"$ROOT/tests/baremetal" \
  -c "$ROOT/tests/gem5/diff_crypdom_test.S" -o "$OUTDIR/diff_crypdom_test.o"
"$LLD" -T "$ROOT/tests/baremetal/link.ld" \
  "$OUTDIR/diff_crypdom_test.o" -o "$OUTDIR/diff_crypdom_test.elf"

for rounds in 9 6 3; do
  echo "=== [M9] 89-assertion ISA suite: QEMU vs gem5 Atomic vs gem5 Timing (r=$rounds) ==="
  timeout 30 "$QEMU" -M virt -m 256 -nographic -bios none \
    -cpu "rv64,xcrypdom=true,crypdom-rounds=$rounds,crypdom-seed=42" \
    -kernel "$OUTDIR/crypdom_isa_test.elf"
  echo "  [PASS] QEMU (r=$rounds)"

  for cpu in atomic timing; do
    timeout 60 "$GEM5" -d "$OUTDIR/m5out_isa_${cpu}_r${rounds}" "$BM_CFG" \
      --kernel "$OUTDIR/crypdom_isa_test.elf" \
      --cpu-type "$cpu" \
      --crypdom --crypdom-rounds "$rounds" \
      > "$OUTDIR/isa_${cpu}_r${rounds}.stdout" 2> "$OUTDIR/isa_${cpu}_r${rounds}.stderr"
    echo "  [PASS] gem5 $cpu (r=$rounds)"
  done

  echo "=== [M9] Bit-exact QEMU vs gem5 differential oracle (r=$rounds) ==="
  timeout 30 "$QEMU" -M virt -m 256 -nographic -bios none \
    -cpu "rv64,xcrypdom=true,crypdom-rounds=$rounds,crypdom-seed=42" \
    -kernel "$OUTDIR/diff_crypdom_test.elf" \
    > /dev/null 2> "$OUTDIR/diff_qemu_r${rounds}.out"

  for cpu in atomic timing; do
    timeout 60 "$GEM5" -d "$OUTDIR/m5out_diff_${cpu}_r${rounds}" "$BM_CFG" \
      --kernel "$OUTDIR/diff_crypdom_test.elf" \
      --cpu-type "$cpu" \
      --crypdom --crypdom-rounds "$rounds" \
      > "$OUTDIR/diff_${cpu}_r${rounds}.stdout" 2> "$OUTDIR/diff_${cpu}_r${rounds}.raw_err"
    # Filter gem5 warn/info lines, keeping only structured KEY=VAL lines
    grep -E '^[A-Z][A-Z0-9]?=-?[0-9]+$' "$OUTDIR/diff_${cpu}_r${rounds}.raw_err" \
      > "$OUTDIR/diff_${cpu}_r${rounds}.out"
    diff -u "$OUTDIR/diff_qemu_r${rounds}.out" "$OUTDIR/diff_${cpu}_r${rounds}.out"
    echo "  [PASS] Bit-exact match: QEMU == gem5 $cpu (r=$rounds, $(wc -l < "$OUTDIR/diff_${cpu}_r${rounds}.out") checkpoints)"
  done
done

echo "=== [M9] ALL BAREMETAL & DIFFERENTIAL GATES PASSED 100%! ==="
