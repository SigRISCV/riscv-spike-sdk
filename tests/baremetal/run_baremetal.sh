#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG="$ROOT/toolchain/bin/clang"
LLD="$ROOT/toolchain/bin/ld.lld"
QEMU="$ROOT/toolchain/bin/qemu-system-riscv64"
OUTDIR="$ROOT/build/tests/baremetal"
mkdir -p "$OUTDIR"

echo "=== Building CrypDom baremetal ISA test ==="
"$CLANG" -target riscv64-unknown-elf -march=rv64imafdc_zifencei_zicsr -mabi=lp64d \
  -mno-relax -nostdlib -ffreestanding -I"$ROOT/tests/baremetal" \
  -c "$ROOT/tests/baremetal/crypdom_isa_test.S" -o "$OUTDIR/crypdom_isa_test.o"

"$LLD" -T "$ROOT/tests/baremetal/link.ld" \
  "$OUTDIR/crypdom_isa_test.o" -o "$OUTDIR/crypdom_isa_test.elf"

for rounds in 9 6 3; do
  echo "=== Running baremetal ISA suite on QEMU (crypdom-rounds=$rounds) ==="
  timeout 30 "$QEMU" -M virt -m 256 -nographic -bios none \
    -cpu "rv64,xcrypdom=true,crypdom-rounds=$rounds,crypdom-seed=42" \
    -kernel "$OUTDIR/crypdom_isa_test.elf"
  echo "[PASS] QEMU baremetal ISA suite passed (rounds=$rounds)!"
done
