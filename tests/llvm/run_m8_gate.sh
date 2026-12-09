#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/zyy/sigriscv/riscv-spike-sdk-new"
BIN="$ROOT/toolchain/bin"
SYSROOT="$ROOT/rootfs/freebsd_sysroot"
M8_OUT="$ROOT/rootfs/bench/m8"

echo "=== [M8.0] Rebuild libcrypdom.a with CrypDom toolchain ==="
make -C "$ROOT" libcrypdom

echo "=== [M8.1] Clean & compile M8 E2E suite across all 8 CrypDom configurations ==="
rm -rf "$M8_OUT"
mkdir -p "$M8_OUT"

BASE_FLAGS="--target=riscv64-unknown-freebsd16.0 --sysroot=$SYSROOT -fuse-ld=lld -mcrypdom -Wall -Wextra -Werror"
SRCS="$ROOT/tests/llvm/m8_e2e_tu1.c $ROOT/tests/llvm/m8_e2e_tu2.c"

CONFIGS=(
  "m8_O0:-O0"
  "m8_O1:-O1"
  "m8_O2:-O2"
  "m8_O3:-O3"
  "m8_O2_spillall:-O2 -mcrypdom-spill=all"
  "m8_O0_spillall:-O0 -mcrypdom-spill=all"
  "m8_O2_all64:-O2 -mcrypdom-protect-data=all-64bit"
  "m8_O2_fidoff:-O2 -mcrypdom-fid-mode=off"
)

for entry in "${CONFIGS[@]}"; do
  name="${entry%%:*}"
  flags="${entry#*:}"
  echo "  [CC] $name ($flags)"
  "$BIN/clang" $BASE_FLAGS $flags $SRCS -lpthread -o "$M8_OUT/$name"
  # Verify PT_RISCV_CRYPDOM is present and .crypdom_meta was stripped
  "$BIN/llvm-readelf" -l "$M8_OUT/$name" | grep -q "0x70000010\|PT_RISCV_CRYPDOM" \
    || { echo "[FAIL] $name missing PT_RISCV_CRYPDOM"; exit 1; }
  ! "$BIN/llvm-readelf" -S "$M8_OUT/$name" | grep -q "\.crypdom_meta" \
    || { echo "[FAIL] $name leaked .crypdom_meta"; exit 1; }
done

cat > "$M8_OUT/run_all.sh" <<'EOF'
#!/bin/sh
set -e
mount -uw /
for bin in m8_O0 m8_O1 m8_O2 m8_O3 m8_O2_spillall m8_O0_spillall m8_O2_all64 m8_O2_fidoff; do
  echo ">>> Running $bin ..."
  /bench/m8/$bin -a -b hello
done
echo "=== ALL 8 M8 CONFIGS PASSED ==="
EOF
chmod +x "$M8_OUT/run_all.sh"

echo "=== [M8.2] Pack bench.img and run all 8 binaries LIVE on 2-CPU SMP QEMU + FreeBSD 16.0 ==="
make -C "$ROOT" bench-image

python3 "$ROOT/scripts/verify-qemu-boot.py" \
  --qemu "$BIN/qemu-system-riscv64" \
  --bios "$ROOT/build/opensbi/platform/generic/firmware/fw_jump.elf" \
  --kernel "$SYSROOT/boot/kernel/kernel" \
  --rootfs "$ROOT/rootfs/freebsd_sysroot.img" \
  --bench "$ROOT/rootfs/bench.img" \
  --cpu "rv64,xcrypdom=true,crypdom-trace-faults=true" \
  --cmd "mount -o ro /dev/vtbd1p1 /bench && sh /bench/m8/run_all.sh" \
  --timeout 180 -- -smp 2

echo "=== M8 GATE: 100% PASS ==="
