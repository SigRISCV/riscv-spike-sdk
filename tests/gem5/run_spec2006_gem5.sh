#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GEM5="$ROOT/toolchain/bin/gem5.opt"
FBSD_CFG="$ROOT/repo/gem5/configs/crypdom/freebsd.py"
SYSROOT="$ROOT/rootfs/freebsd_sysroot.img"
BENCH_IMG="$ROOT/rootfs/bench.img"
CKPT_DIR="$ROOT/build/gem5_ckpt/freebsd_postboot_2g"
OUTDIR="$ROOT/build/tests/gem5/spec2006"

CALIBRATE=0
CPUS="o3"
FILTER_BENCH=""
TIMEOUT_SEC=2400

while [ $# -gt 0 ]; do
  case "$1" in
    --calibrate) CALIBRATE=1; shift ;;
    --cpu) CPUS="$2"; shift 2 ;;
    --bench) FILTER_BENCH="$2"; shift 2 ;;
    --outdir) OUTDIR="$2"; shift 2 ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$OUTDIR/scripts"

echo "=== [1/3] Ensure 2GiB FreeBSD post-boot gem5 checkpoint exists ==="
CKPT_CPT="$(ls -d "$CKPT_DIR"/cpt.* 2>/dev/null | sort | tail -n 1 || true)"
if [ -z "$CKPT_CPT" ]; then
  echo "  [INFO] Creating 2GiB FreeBSD post-boot checkpoint..."
  mkdir -p "$CKPT_DIR"
  cat > "$OUTDIR/scripts/noop.sh" << 'NOOP'
#!/bin/sh
echo "CKPT_2G_OK"
NOOP
  timeout 600 "$GEM5" -d "$OUTDIR/m5_ckpt_boot" "$FBSD_CFG" \
    --cpu-type atomic --mem-size 2GiB \
    --disk-image "$SYSROOT" \
    --bench-image "$BENCH_IMG" \
    --checkpoint-dir "$CKPT_DIR" \
    --readfile "$OUTDIR/scripts/noop.sh" \
    --kernel-args="init_script=/sbin/gem5-init.sh gem5_ckpt=1" \
    --crypdom --crypdom-rounds 9 > "$OUTDIR/ckpt_boot.stdout" 2> "$OUTDIR/ckpt_boot.stderr"
  CKPT_CPT="$(ls -d "$CKPT_DIR"/cpt.* 2>/dev/null | sort | tail -n 1 || true)"
fi
if [ -z "$CKPT_CPT" ]; then
  echo "  [FAIL] 2GiB checkpoint missing in $CKPT_DIR" >&2
  exit 1
fi
echo "  [OK] Checkpoint: $CKPT_CPT"

# Workload generator: writes guest script for (bench, mode)
# All filesystem setup happens BEFORE /sbin/m5 resetstats; ONLY the target binary runs in ROI.
make_guest_script() {
  local bench="$1"
  local mode="$2"
  local sc="$3"
  local B="/bench/spec2006/$bench"
  local W="/tmp/spec_work/$bench"
  local setup=""
  local cmd=""

  case "$bench" in
    400.perlbench)
      local iters="${SPEC_PERLBENCH_ITERS:-2000}"
      setup="mkdir -p $W
for f in $B/data/all/input/* $B/data/ref/input/*; do [ -e \"\$f\" ] && ln -sfn \"\$f\" \"$W/\$(basename \"\$f\")\"; done
cd $W"
      cmd="PERLBENCH_RUNOPS_ITERS=$iters $B/${mode}_perlbench -I. -I./lib checkspam.pl 2 2 4 2 10 0 0 0 0 >/dev/null"
      ;;
    401.bzip2)
      local kb="${SPEC_BZIP2_KB:-2}"
      local inp="${SPEC_BZIP2_INPUT:-$B/data/test/input/dryer.jpg}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_bzip2 $inp $kb >/dev/null"
      ;;
    403.gcc)
      local inp="${SPEC_GCC_INPUT:-$B/data/tiny/input/matrix_mul.in}"
      local opt="${SPEC_GCC_OPT:--O2}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_gcc $opt $inp -o $W/out.s >/dev/null"
      ;;
    429.mcf)
      local inp="${SPEC_MCF_INPUT:-$B/data/gem5/input/inp_800.in}"
      local iters="${SPEC_MCF_ITERS:-2500}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_mcf $inp $iters >/dev/null"
      ;;
    433.milc)
      local iters="${SPEC_MILC_ITERS:-2}"
      setup="mkdir -p $W && cd $W
cat > $W/milc.in <<MILCIN
prompt 0
nflavors 2
nx 4
ny 4
nz 2
nt 2
iseed 1234

warms 0
trajecs 1
traj_between_meas 1
beta 5.6
mass 0.125
u0 1.
microcanonical_time_step 0.2
steps_per_trajectory 1
max_cg_iterations 20
error_per_site .125
error_for_propagator .125
fresh
forget
MILCIN"
      cmd="$B/${mode}_milc $iters < $W/milc.in >/dev/null"
      ;;
    456.hmmer)
      local num="${SPEC_HMMER_NUM:-50}"
      setup="mkdir -p $W && cd $W"
      cmd="HMMER_MAX_ITERS=$num $B/${mode}_hmmer --fixed 0 --mean 325 --num $num --sd 200 --seed 0 $B/data/test/input/bombesin.hmm >/dev/null"
      ;;
    458.sjeng)
      local nodes="${SPEC_SJENG_NODES:-5000}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_sjeng $B/data/test/input/test.txt $nodes >/dev/null"
      ;;
    462.libquantum)
      local qargs="${SPEC_LIBQUANTUM_ARGS:-21 2}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_libquantum $qargs >/dev/null"
      ;;
    464.h264ref)
      local frames="${SPEC_H264_FRAMES:-2}"
      local rdo="${SPEC_H264_RDO:-0}"
      local sr="${SPEC_H264_SR:-4}"
      setup="mkdir -p $W
for f in $B/data/all/input/* $B/data/test/input/*; do [ -e \"\$f\" ] && ln -sfn \"\$f\" \"$W/\$(basename \"\$f\")\"; done
cd $W"
      cmd="$B/${mode}_h264ref -d $W/foreman_test_encoder_baseline.cfg -p FramesToBeEncoded=$frames -p RDOptimization=$rdo -p SearchRange=$sr >/dev/null"
      ;;
    470.lbm)
      local cells="${SPEC_LBM_CELLS:-35000}"
      setup="mkdir -p $W && cd $W"
      cmd="$B/${mode}_lbm $cells $W/reference.dat 0 1 $B/data/test/input/100_100_130_cf_a.of >/dev/null"
      ;;
    *)
      echo "Unknown benchmark: $bench" >&2; exit 1 ;;
  esac

  cat > "$sc" <<GUEST
#!/bin/sh
set -e
mount -t tmpfs -o size=512M tmpfs /tmp 2>/dev/null || true
$setup
echo "=== SPEC_START $bench $mode ==="
/sbin/m5 resetstats
$cmd
/sbin/m5 dumpstats
echo "=== SPEC_DONE $bench $mode ==="
GUEST
  chmod +x "$sc"
}

ALL_BENCHES=(
  400.perlbench
  401.bzip2
  403.gcc
  429.mcf
  433.milc
  456.hmmer
  458.sjeng
  462.libquantum
  464.h264ref
  470.lbm
)

BENCHES=()
for b in "${ALL_BENCHES[@]}"; do
  if [ -z "$FILTER_BENCH" ] || [[ "$b" == *"$FILTER_BENCH"* ]]; then
    BENCHES+=("$b")
  fi
done

if [ "$CALIBRATE" -eq 1 ]; then
  echo "=== [2/3] Calibrating instruction counts on AtomicSimpleCPU (raw, parallel) ==="
  pids=()
  for b in "${BENCHES[@]}"; do
    sc="$OUTDIR/scripts/cal_${b}_raw.sh"
    make_guest_script "$b" "raw" "$sc"
    rdir="$OUTDIR/m5_cal_${b}"
    rm -rf "$rdir"
    (
      timeout 600 "$GEM5" -d "$rdir" "$FBSD_CFG" \
        --cpu-type atomic --mem-size 2GiB \
        --disk-image "$SYSROOT" \
        --bench-image "$BENCH_IMG" \
        --restore-checkpoint "$CKPT_CPT" \
        --readfile "$sc" \
        --crypdom --crypdom-rounds 9 --crypdom-dec-latency 0 \
        > "$OUTDIR/cal_${b}.stdout" 2> "$OUTDIR/cal_${b}.stderr"
    ) &
    pids+=("$!")
  done
  for p in "${pids[@]}"; do wait "$p" || true; done

  echo "=== [3/3] Calibration Summary ==="
  python3 - "$OUTDIR" "${BENCHES[@]}" << 'PYEOF'
import sys, pathlib, re
outdir = pathlib.Path(sys.argv[1])
benches = sys.argv[2:]
print(f"{'Benchmark':<16} {'Status':<8} {'Insts(M)':>12} {'Cycles(M)':>12} {'HostSec':>10}")
for b in benches:
    rdir = outdir / f"m5_cal_{b}"
    term = (rdir / "board.platform.terminal").read_text(errors="replace").replace("\r", "") if (rdir / "board.platform.terminal").exists() else ""
    stats = (rdir / "stats.txt").read_text(errors="replace") if (rdir / "stats.txt").exists() else ""
    ok = f"=== SPEC_DONE {b} raw ===" in term
    blk = stats.split("---------- Begin Simulation Statistics ----------")
    sblk = blk[1] if len(blk) > 1 else stats
    def gs(pat):
        m = re.search(pat, sblk, re.M)
        return float(m.group(1)) if m else 0.0
    insts = gs(r"^board\.processor\.cores\.core\.commitStats0\.numInsts\s+([0-9.eE+-]+)")
    if insts == 0:
        insts = gs(r"^simInsts\s+([0-9.eE+-]+)")
    cyc = gs(r"^board\.processor\.cores\.core\.numCycles\s+([0-9.eE+-]+)")
    hsec = gs(r"^hostSeconds\s+([0-9.eE+-]+)")
    st = "OK" if ok else "FAIL"
    print(f"{b:<16} {st:<8} {insts/1e6:>12.2f} {cyc/1e6:>12.2f} {hsec:>10.2f}")
PYEOF
  exit 0
fi

CONFIGS=(
  "base|raw|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 0"
  "r9_3cyc|crypdom|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 3"
  "r6_2cyc|crypdom|--crypdom --crypdom-rounds 6 --crypdom-dec-latency 2"
  "r3_1cyc|crypdom|--crypdom --crypdom-rounds 3 --crypdom-dec-latency 1"
  "r0_0cyc|crypdom|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 0"
)

echo "=== [2/3] Launching gem5 runs (${#BENCHES[@]} benches x CPUs=[$CPUS] x 5 configs) ==="
pids=()
for b in "${BENCHES[@]}"; do
  for mode in raw crypdom; do
    make_guest_script "$b" "$mode" "$OUTDIR/scripts/${b}_${mode}.sh"
  done
  for cpu in $CPUS; do
    for cspec in "${CONFIGS[@]}"; do
      IFS="|" read -r clabel cmode cflags <<< "$cspec"
      rdir="$OUTDIR/m5_${cpu}_${b}_${clabel}"
      rm -rf "$rdir"
      (
        timeout "$TIMEOUT_SEC" "$GEM5" -d "$rdir" "$FBSD_CFG" \
          --cpu-type "$cpu" --mem-size 2GiB \
          --disk-image "$SYSROOT" \
          --bench-image "$BENCH_IMG" \
          --restore-checkpoint "$CKPT_CPT" \
          --readfile "$OUTDIR/scripts/${b}_${cmode}.sh" \
          $cflags > "$OUTDIR/${cpu}_${b}_${clabel}.stdout" 2> "$OUTDIR/${cpu}_${b}_${clabel}.stderr"
      ) &
      pids+=("$!")
    done
  done
done

echo "  Launched ${#pids[@]} parallel gem5 jobs; waiting for completion..."
fail=0
for pid in "${pids[@]}"; do
  if ! wait "$pid"; then
    fail=$((fail + 1))
  fi
done
echo "  All jobs finished (exit failures: $fail)."

echo "=== [3/3] Parse & Summarize SPEC CPU2006 Results ==="
python3 - "$OUTDIR" "$CPUS" "${BENCHES[@]}" << 'PYEOF'
import sys, pathlib, re, math

outdir = pathlib.Path(sys.argv[1])
cpus = sys.argv[2].split()
benches = sys.argv[3:]
configs = ["base", "r9_3cyc", "r6_2cyc", "r3_1cyc", "r0_0cyc"]

def parse_run(cpu, b, clabel):
    rdir = outdir / f"m5_{cpu}_{b}_{clabel}"
    term = (rdir / "board.platform.terminal").read_text(errors="replace").replace("\r", "") if (rdir / "board.platform.terminal").exists() else ""
    stats = (rdir / "stats.txt").read_text(errors="replace") if (rdir / "stats.txt").exists() else ""
    mode = "raw" if clabel == "base" else "crypdom"
    ok = f"=== SPEC_DONE {b} {mode} ===" in term
    blk = stats.split("---------- Begin Simulation Statistics ----------")
    sblk = blk[1] if len(blk) > 1 else stats
    def gs(pat):
        m = re.search(pat, sblk, re.M)
        return float(m.group(1)) if m else 0.0
    cyc = gs(r"^board\.processor\.cores\.core\.numCycles\s+([0-9.eE+-]+)")
    insts = gs(r"^board\.processor\.cores\.core\.commitStats0\.numInsts\s+([0-9.eE+-]+)")
    ipc = gs(r"^board\.processor\.cores\.core\.ipc\s+([0-9.eE+-]+)")
    return dict(ok=ok, cyc=cyc, insts=insts, ipc=ipc)

for cpu in cpus:
    print(f"\n==================== gem5 {cpu.upper()}CPU SPEC CPU2006 (1 GHz, 16K/64K/256K, 2GiB DDR3-1600) ====================")
    print(f"{'Benchmark':<15} {'BaseCyc(M)':>11} {'BaseInst(M)':>12} {'BaseIPC':>8} {'3-cyc(r9)':>10} {'2-cyc(r6)':>10} {'1-cyc(r3)':>10} {'0-cyc(r0)':>10} {'dInst%(r9)':>11}")
    ratios = {c: [] for c in configs[1:]}
    inst_ratios = []
    for b in benches:
        res = {c: parse_run(cpu, b, c) for c in configs}
        base = res["base"]
        if not base["ok"] or base["cyc"] <= 0:
            print(f"{b:<15}   [FAILED base]")
            continue
        cells = []
        for c in configs[1:]:
            r = res[c]
            if r["ok"] and r["cyc"] > 0:
                ov = (r["cyc"] / base["cyc"] - 1.0) * 100.0
                ratios[c].append(r["cyc"] / base["cyc"])
                cells.append(f"{ov:+9.2f}%")
            else:
                cells.append(f"{'FAIL':>10}")
        if res["r9_3cyc"]["ok"] and base["insts"] > 0:
            di = (res["r9_3cyc"]["insts"] / base["insts"] - 1.0) * 100.0
            inst_ratios.append(res["r9_3cyc"]["insts"] / base["insts"])
            di_s = f"{di:+10.2f}%"
        else:
            di_s = f"{'N/A':>11}"
        print(f"{b:<15} {base['cyc']/1e6:>11.2f} {base['insts']/1e6:>12.2f} {base['ipc']:>8.3f} {cells[0]} {cells[1]} {cells[2]} {cells[3]} {di_s}")
    gm_cells = []
    for c in configs[1:]:
        if ratios[c]:
            gm = (math.prod(ratios[c]) ** (1.0 / len(ratios[c])) - 1.0) * 100.0
            gm_cells.append(f"{gm:+9.2f}%")
        else:
            gm_cells.append(f"{'N/A':>10}")
    gm_i = f"{(math.prod(inst_ratios)**(1.0/len(inst_ratios))-1.0)*100.0:+10.2f}%" if inst_ratios else f"{'N/A':>11}"
    print("-" * 95)
    n_gm = len(ratios['r9_3cyc'])
    gm_lbl = f'GEOMEAN({n_gm})'
    print(f"{gm_lbl:<15} {'':>11} {'':>12} {'':>8} {gm_cells[0]} {gm_cells[1]} {gm_cells[2]} {gm_cells[3]} {gm_i}")
PYEOF
