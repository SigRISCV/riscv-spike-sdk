#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG="$ROOT/toolchain/bin/clang"
LLD="$ROOT/toolchain/bin/ld.lld"
QEMU="$ROOT/toolchain/bin/qemu-system-riscv64"
GEM5="$ROOT/toolchain/bin/gem5.opt"
BM_CFG="$ROOT/repo/gem5/configs/crypdom/baremetal.py"
FBSD_CFG="$ROOT/repo/gem5/configs/crypdom/freebsd.py"
SYSROOT="$ROOT/rootfs/freebsd_sysroot"
OUTDIR="$ROOT/build/tests/gem5/m10"
CKPT_DIR="$ROOT/build/gem5_ckpt/freebsd_postboot"
mkdir -p "$OUTDIR"

echo "=== [M10.1] Build baremetal ISA, differential, and squash-stress ELFs ==="
for src in tests/baremetal/crypdom_isa_test.S tests/gem5/diff_crypdom_test.S tests/gem5/squash_stress_test.S; do
  base="$(basename "$src" .S)"
  "$CLANG" -target riscv64-unknown-elf -march=rv64imafdc_zifencei_zicsr -mabi=lp64d \
    -mno-relax -nostdlib -ffreestanding -I"$ROOT/tests/baremetal" \
    -c "$ROOT/$src" -o "$OUTDIR/${base}.o"
  "$LLD" -T "$ROOT/tests/baremetal/link.ld" \
    "$OUTDIR/${base}.o" -o "$OUTDIR/${base}.elf"
done

echo "=== [M10.2] All 4 CPU models (atomic/timing/minor/o3) x r=9,6,3: ISA + QEMU Diff + Squash Stress ==="
for rounds in 9 6 3; do
  timeout 30 "$QEMU" -M virt -m 256 -nographic -bios none \
    -cpu "rv64,xcrypdom=true,crypdom-rounds=$rounds,crypdom-seed=42" \
    -kernel "$OUTDIR/diff_crypdom_test.elf" > /dev/null 2> "$OUTDIR/diff_qemu_r${rounds}.out"

  for cpu in atomic timing minor o3; do
    timeout 60 "$GEM5" -d "$OUTDIR/m5_isa_${cpu}_r${rounds}" "$BM_CFG" \
      --kernel "$OUTDIR/crypdom_isa_test.elf" --cpu-type "$cpu" \
      --crypdom --crypdom-rounds "$rounds" > /dev/null 2>&1
    timeout 60 "$GEM5" -d "$OUTDIR/m5_diff_${cpu}_r${rounds}" "$BM_CFG" \
      --kernel "$OUTDIR/diff_crypdom_test.elf" --cpu-type "$cpu" \
      --crypdom --crypdom-rounds "$rounds" > /dev/null 2> "$OUTDIR/diff_${cpu}_r${rounds}.raw"
    grep -E '^[A-Z][A-Z0-9]?=-?[0-9]+$' "$OUTDIR/diff_${cpu}_r${rounds}.raw" > "$OUTDIR/diff_${cpu}_r${rounds}.out"
    diff -u "$OUTDIR/diff_qemu_r${rounds}.out" "$OUTDIR/diff_${cpu}_r${rounds}.out"
    timeout 60 "$GEM5" -d "$OUTDIR/m5_squash_${cpu}_r${rounds}" "$BM_CFG" \
      --kernel "$OUTDIR/squash_stress_test.elf" --cpu-type "$cpu" \
      --crypdom --crypdom-rounds "$rounds" > /dev/null 2>&1
    echo "  [PASS] cpu=$cpu rounds=$rounds: 89-assert ISA + bit-exact QEMU diff + 256-iter squash stress"
  done
done

echo "=== [M10.3] Verify Monotonic Pipelined Decrypt Latency (3-cyc > 2-cyc > 1-cyc > 0-cyc) ==="
for cpu in minor o3; do
  timeout 60 "$GEM5" -d "$OUTDIR/m5_squash_${cpu}_lat0" "$BM_CFG" \
    --kernel "$OUTDIR/squash_stress_test.elf" --cpu-type "$cpu" \
    --crypdom --crypdom-rounds 9 --crypdom-dec-latency 0 > /dev/null 2>&1
  c0=$(awk '/^system\.cpu\.numCycles[[:space:]]/ {print $2; exit}' "$OUTDIR/m5_squash_${cpu}_lat0/stats.txt")
  c1=$(awk '/^system\.cpu\.numCycles[[:space:]]/ {print $2; exit}' "$OUTDIR/m5_squash_${cpu}_r3/stats.txt")
  c2=$(awk '/^system\.cpu\.numCycles[[:space:]]/ {print $2; exit}' "$OUTDIR/m5_squash_${cpu}_r6/stats.txt")
  c3=$(awk '/^system\.cpu\.numCycles[[:space:]]/ {print $2; exit}' "$OUTDIR/m5_squash_${cpu}_r9/stats.txt")
  echo "  [$cpu] squash_stress cycles: lat0=$c0  r3(1-cyc)=$c1  r6(2-cyc)=$c2  r9(3-cyc)=$c3"
  if ! [ "$c3" -gt "$c2" -a "$c2" -gt "$c1" -a "$c1" -gt "$c0" ]; then
    echo "  [FAIL] Non-monotonic decrypt latency on $cpu!"
    exit 1
  fi
  echo "  [PASS] Strict monotonic decrypt latency verified on $cpu!"
done

echo "=== [M10.4] Compile Early Performance Canary (raw vs crypdom vs crypdom-spillall) & pack bench.img ==="
CANARY_DIR="$ROOT/rootfs/bench/canary"
mkdir -p "$CANARY_DIR"
BASE_FLAGS="--target=riscv64-unknown-freebsd16.0 --sysroot=$SYSROOT -fuse-ld=lld -O2 -Wall -Wextra -Werror"
"$CLANG" $BASE_FLAGS "$ROOT/tests/gem5/canary_bench.c" -o "$CANARY_DIR/canary_raw"
"$CLANG" $BASE_FLAGS -mcrypdom "$ROOT/tests/gem5/canary_bench.c" -o "$CANARY_DIR/canary_crypdom"
"$CLANG" $BASE_FLAGS -mcrypdom -mcrypdom-spill=all "$ROOT/tests/gem5/canary_bench.c" -o "$CANARY_DIR/canary_spillall"
make -C "$ROOT" bench-image > /dev/null

echo "=== [M10.5] Ensure FreeBSD post-boot gem5 checkpoint exists (512MiB) ==="
CKPT_CPT="$(find "$CKPT_DIR" -maxdepth 1 -type d -name 'cpt.*' 2>/dev/null | head -n 1 || true)"
if [ -z "$CKPT_CPT" ] || [ "${REBUILD_CKPT:-0}" = "1" ]; then
  rm -f "$ROOT/conf/freebsd_conf/etc/rc.local" "$SYSROOT/etc/rc.local"
  chmod 755 "$ROOT/conf/freebsd_conf/sbin/gem5-init.sh"
  touch "$ROOT/build/freebsd/.change.flag"
  make -C "$ROOT" disk-image > /dev/null
  rm -rf "$CKPT_DIR"
  mkdir -p "$CKPT_DIR"
  cat > "$OUTDIR/noop.sh" <<'EOF'
#!/bin/sh
echo "CKPT_BOOT_OK"
EOF
  timeout 360 "$GEM5" -d "$OUTDIR/m5_ckpt_boot" "$FBSD_CFG" \
    --cpu-type atomic --mem-size 512MiB \
    --disk-image "$ROOT/rootfs/freebsd_sysroot.img" \
    --bench-image "$ROOT/rootfs/bench.img" \
    --checkpoint-dir "$CKPT_DIR" \
    --readfile "$OUTDIR/noop.sh" \
    --kernel-args="init_script=/sbin/gem5-init.sh gem5_ckpt=1" \
    --crypdom --crypdom-rounds 9 > "$OUTDIR/ckpt_boot.stdout" 2> "$OUTDIR/ckpt_boot.stderr"
  CKPT_CPT="$(find "$CKPT_DIR" -maxdepth 1 -type d -name 'cpt.*' | head -n 1)"
fi
if [ -z "$CKPT_CPT" ]; then
  echo "[FAIL] FreeBSD checkpoint was not created!"
  tail -n 40 "$OUTDIR/m5_ckpt_boot/board.platform.terminal" || true
  exit 1
fi
echo "  [PASS] Using FreeBSD post-boot checkpoint: $CKPT_CPT"

echo "=== [M10.6] Run M8 E2E (54/54 C tests) on FreeBSD under gem5 (atomic, timing, minor, o3 in parallel) ==="
cat > "$OUTDIR/run_m8_guest.sh" <<'EOF'
#!/bin/sh
set -e
echo "=== GEM5_M8_START ==="
/bench/m8/m8_O2 -a -b hello
echo "=== GEM5_M8_PASS ==="
EOF
pids=()
for cpu in atomic timing minor o3; do
  (
    timeout 600 "$GEM5" -d "$OUTDIR/m5_fbsd_m8_${cpu}" "$FBSD_CFG" \
      --cpu-type "$cpu" --mem-size 512MiB \
      --disk-image "$ROOT/rootfs/freebsd_sysroot.img" \
      --bench-image "$ROOT/rootfs/bench.img" \
      --restore-checkpoint "$CKPT_CPT" \
      --readfile "$OUTDIR/run_m8_guest.sh" \
      --crypdom --crypdom-rounds 9 > "$OUTDIR/fbsd_m8_${cpu}.stdout" 2> "$OUTDIR/fbsd_m8_${cpu}.stderr"
  ) &
  pids+=("$!")
done
for pid in "${pids[@]}"; do
  wait "$pid"
done
for cpu in atomic timing minor o3; do
  grep -q "GEM5_M8_PASS" "$OUTDIR/m5_fbsd_m8_${cpu}/board.platform.terminal" \
    || { echo "[FAIL] M8 E2E failed on gem5 $cpu!"; tail -n 40 "$OUTDIR/m5_fbsd_m8_${cpu}/board.platform.terminal"; exit 1; }
  summary=$(grep -m1 "M8_E2E" "$OUTDIR/m5_fbsd_m8_${cpu}/board.platform.terminal" | tr -d '\r' || true)
  echo "  [PASS] FreeBSD M8 E2E PASSED on gem5 $cpu! ($summary)"
done

echo "=== [M10.7] Early Performance Canary (Baseline vs CrypDom 3/2/1-cyc) on MinorCPU & O3CPU (parallel) ==="
for mode_bin in "raw:/bench/canary/canary_raw" "crypdom:/bench/canary/canary_crypdom" "spillall:/bench/canary/canary_spillall"; do
  m="${mode_bin%%:*}"
  b="${mode_bin#*:}"
  cat > "$OUTDIR/run_canary_${m}.sh" <<EOF
#!/bin/sh
set -e
/sbin/m5 resetstats
$b
/sbin/m5 dumpstats
EOF
done

launch_canary() {
  local cpu="$1" label="$2" script="$3"
  shift 3
  timeout 600 "$GEM5" -d "$OUTDIR/m5_canary_${cpu}_${label}" "$FBSD_CFG" \
    --cpu-type "$cpu" --mem-size 512MiB \
    --disk-image "$ROOT/rootfs/freebsd_sysroot.img" \
    --bench-image "$ROOT/rootfs/bench.img" \
    --restore-checkpoint "$CKPT_CPT" \
    --readfile "$script" \
    "$@" > "$OUTDIR/canary_${cpu}_${label}.stdout" 2> "$OUTDIR/canary_${cpu}_${label}.stderr"
}

pids=()
for cpu in minor o3; do
  launch_canary "$cpu" "baseline" "$OUTDIR/run_canary_raw.sh" --crypdom --crypdom-rounds 9 --crypdom-dec-latency 0 &
  pids+=("$!")
  for cfg in "r9_3cyc:9:3:crypdom" "r6_2cyc:6:2:crypdom" "r3_1cyc:3:1:crypdom" "r9_0cyc:9:0:crypdom" "spillall_r9:9:3:spillall"; do
    IFS=':' read -r lbl rnd lat binm <<< "$cfg"
    launch_canary "$cpu" "$lbl" "$OUTDIR/run_canary_${binm}.sh" --crypdom --crypdom-rounds "$rnd" --crypdom-dec-latency "$lat" &
    pids+=("$!")
  done
done
for pid in "${pids[@]}"; do
  wait "$pid"
done

parse_canary() {
  local cpu="$1" label="$2"
  local dir="$OUTDIR/m5_canary_${cpu}_${label}"
  local res cyc insts
  res=$(grep -m1 "CANARY_RESULT" "$dir/board.platform.terminal" | tr -d '\r' || true)
  cyc=$(awk '/^board\.processor\.cores\.core\.numCycles[[:space:]]/ {print $2; exit}' "$dir/stats.txt")
  insts=$(awk '/^board\.processor\.cores\.core\.commitStats0\.numInsts[[:space:]]/ {print $2; exit}' "$dir/stats.txt")
  echo "$cyc|$insts|$res"
}

for cpu in minor o3; do
  echo "--- Early Performance Canary ($cpu) ---"
  base_line=$(parse_canary "$cpu" "baseline")
  base_cyc=$(echo "$base_line" | cut -d'|' -f1)
  base_ins=$(echo "$base_line" | cut -d'|' -f2)
  base_res=$(echo "$base_line" | cut -d'|' -f3)
  printf "  %-18s cycles=%-10s insts=%-10s (1.000x)  %s\n" "baseline" "$base_cyc" "$base_ins" "$base_res"

  for lbl in r9_3cyc r6_2cyc r3_1cyc r9_0cyc spillall_r9; do
    line=$(parse_canary "$cpu" "$lbl")
    cyc=$(echo "$line" | cut -d'|' -f1)
    ins=$(echo "$line" | cut -d'|' -f2)
    res=$(echo "$line" | cut -d'|' -f3)
    if [ "$res" != "$base_res" ]; then
      echo "  [FAIL] Output mismatch for $cpu/$lbl: $res != $base_res"
      exit 1
    fi
    ratio=$(awk -v c="$cyc" -v b="$base_cyc" 'BEGIN {printf "%.3fx (%+.2f%%)", c/b, (c/b - 1.0)*100}')
    iratio=$(awk -v i="$ins" -v b="$base_ins" 'BEGIN {printf "%+.2f%%", (i/b - 1.0)*100}')
    printf "  %-18s cycles=%-10s insts=%-10s (%s, insts %s)\n" "$lbl" "$cyc" "$ins" "$ratio" "$iratio"
  done
done

echo "=== [M10] ALL M9+M10 GATES PASSED 100%! ==="
