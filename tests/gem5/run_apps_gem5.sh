#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GEM5="$ROOT/toolchain/bin/gem5.opt"
FBSD_CFG="$ROOT/repo/gem5/configs/crypdom/freebsd.py"
SYSROOT="$ROOT/rootfs/freebsd_sysroot.img"
BENCH_IMG="$ROOT/rootfs/bench.img"
CKPT_DIR="$ROOT/build/gem5_ckpt/freebsd_postboot_2g"
OUTDIR="$ROOT/build/tests/gem5/apps"

CALIBRATE=0
CPUS="o3"
FILTER_APP=""
TIMEOUT_SEC=3600

while [ $# -gt 0 ]; do
  case "$1" in
    --calibrate) CALIBRATE=1; shift ;;
    --cpu) CPUS="$2"; shift 2 ;;
    --app) FILTER_APP="$2"; shift 2 ;;
    --outdir) OUTDIR="$2"; shift 2 ;;
    --timeout) TIMEOUT_SEC="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$OUTDIR/scripts"

echo "=== [1/3] Ensure 2GiB FreeBSD post-boot gem5 checkpoint exists ==="
CKPT_CPT="$(ls -d "$CKPT_DIR"/cpt.* 2>/dev/null | sort | tail -n 1 || true)"
if [ -z "$CKPT_CPT" ]; then
  echo "  [FAIL] 2GiB checkpoint missing in $CKPT_DIR" >&2
  exit 1
fi
echo "  [OK] Checkpoint: $CKPT_CPT"

# Workload generator matching benchmark/app/payloads/cases.json (scaled profile)
# Includes pre-ROI page-cache warmup matching the old SDK methodology.
make_guest_script() {
  local app="$1"
  local mode="$2"
  local sc="$3"
  local D="/bench/app/$app/$mode"
  local setup="cd $D"
  local warm=""
  local cmd=""

  case "$app" in
    sqlite)
      local rows="${APP_SQLITE_ROWS:-2000}"
      warm="./sqlite 20 > /dev/null 2>&1"
      cmd="./sqlite $rows"
      ;;
    zstd)
      local iters="${APP_ZSTD_ITERS:-1}"
      warm="./zstd 1 > /dev/null 2>&1"
      cmd="./zstd $iters"
      ;;
    lua)
      local script="${APP_LUA_SCRIPT:-complex-workload.lua}"
      warm="./lua workload.lua 2 > /dev/null 2>&1"
      cmd="./lua $script"
      ;;
    git)
      warm="/bin/sh ./scan-workload.sh > /dev/null 2>&1"
      cmd="/bin/sh ./scan-workload.sh"
      ;;
    nginx)
      local reqs="${APP_NGINX_REQS:-800}"
      setup="/sbin/ifconfig lo0 inet 127.0.0.1 up
cd $D"
      warm="/bin/sh ./workload-http.sh 20 > /dev/null 2>&1"
      cmd="/bin/sh ./workload-http.sh $reqs"
      ;;
    jq)
      warm="cat input.json > /dev/null && ./jq --version > /dev/null 2>&1"
      cmd="/bin/sh ./workload.sh"
      ;;
    libxml2)
      local recs="${APP_LIBXML2_RECS:-2000}"
      local rnds="${APP_LIBXML2_ROUNDS:-2}"
      warm="./libxml2 200 1 > /dev/null 2>&1"
      cmd="./libxml2 $recs $rnds"
      ;;
    *)
      echo "Unknown app: $app" >&2; exit 1 ;;
  esac

  cat > "$sc" <<GUEST
#!/bin/sh
set -u
export LC_ALL=C
mount -t tmpfs -o size=512M tmpfs /tmp 2>/dev/null || true
$setup
echo "=== APP_WARMUP $app $mode ==="
$warm || { echo "=== APP_WARMUP_FAIL $app $mode ==="; /sbin/m5 exit; exit 1; }
echo "=== APP_START $app $mode ==="
/sbin/m5 resetstats
rc=0
$cmd > /tmp/app_out.txt 2> /tmp/app_err.txt || rc=\$?
/sbin/m5 dumpstats
cat /tmp/app_out.txt
cat /tmp/app_err.txt >&2 || true
if [ "\$rc" -eq 0 ] && grep -q "^APP_OK $app " /tmp/app_out.txt; then
  echo "=== APP_DONE $app $mode ==="
else
  echo "=== APP_FAIL $app $mode rc=\$rc ==="
fi
GUEST
  chmod +x "$sc"
}

ALL_APPS=(
  sqlite
  zstd
  lua
  git
  nginx
  libxml2
)

APPS=()
for a in "${ALL_APPS[@]}"; do
  if [ -z "$FILTER_APP" ] || [[ ",$FILTER_APP," == *",$a,"* ]]; then
    APPS+=("$a")
  fi
done

if [ "$CALIBRATE" -eq 1 ]; then
  echo "=== [2/3] Calibrating 6-app instruction counts on AtomicSimpleCPU (raw, parallel) ==="
  pids=()
  for a in "${APPS[@]}"; do
    sc="$OUTDIR/scripts/cal_${a}_raw.sh"
    make_guest_script "$a" "raw" "$sc"
    rdir="$OUTDIR/m5_cal_${a}"
    rm -rf "$rdir"
    (
      timeout 600 "$GEM5" -d "$rdir" "$FBSD_CFG" \
        --cpu-type atomic --mem-size 2GiB \
        --disk-image "$SYSROOT" \
        --bench-image "$BENCH_IMG" \
        --restore-checkpoint "$CKPT_CPT" \
        --readfile "$sc" \
        --crypdom --crypdom-rounds 9 --crypdom-dec-latency 0 \
        > "$OUTDIR/cal_${a}.stdout" 2> "$OUTDIR/cal_${a}.stderr"
    ) &
    pids+=("$!")
  done
  for p in "${pids[@]}"; do wait "$p" || true; done

  echo "=== [3/3] Calibration Summary ==="
  python3 - "$OUTDIR" "${APPS[@]}" << "PYEOF"
import sys, pathlib, re
outdir = pathlib.Path(sys.argv[1])
apps = sys.argv[2:]
print(f"{'App':<12} {'Status':<8} {'Insts(M)':>12} {'Cycles(M)':>12} {'HostSec':>10}")
for a in apps:
    rdir = outdir / f"m5_cal_{a}"
    term = (rdir / "board.platform.terminal").read_text(errors="replace").replace("\r", "") if (rdir / "board.platform.terminal").exists() else ""
    stats = (rdir / "stats.txt").read_text(errors="replace") if (rdir / "stats.txt").exists() else ""
    ok = f"=== APP_DONE {a} raw ===" in term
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
    print(f"{a:<12} {'OK' if ok else 'FAIL':<8} {insts/1e6:>12.2f} {cyc/1e6:>12.2f} {hsec:>10.2f}")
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

echo "=== [2/3] Launching gem5 runs (${#APPS[@]} apps x CPUs=[$CPUS] x 5 configs) ==="
pids=()
for a in "${APPS[@]}"; do
  for mode in raw crypdom; do
    make_guest_script "$a" "$mode" "$OUTDIR/scripts/${a}_${mode}.sh"
  done
  for cpu in $CPUS; do
    for cspec in "${CONFIGS[@]}"; do
      IFS="|" read -r clabel cmode cflags <<< "$cspec"
      rdir="$OUTDIR/m5_${cpu}_${a}_${clabel}"
      rm -rf "$rdir"
      (
        timeout "$TIMEOUT_SEC" "$GEM5" -d "$rdir" "$FBSD_CFG" \
          --cpu-type "$cpu" --mem-size 2GiB \
          --disk-image "$SYSROOT" \
          --bench-image "$BENCH_IMG" \
          --restore-checkpoint "$CKPT_CPT" \
          --readfile "$OUTDIR/scripts/${a}_${cmode}.sh" \
          $cflags > "$OUTDIR/${cpu}_${a}_${clabel}.stdout" 2> "$OUTDIR/${cpu}_${a}_${clabel}.stderr"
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

echo "=== [3/3] Parse & Summarize 6-App Results ==="
python3 - "$OUTDIR" "$CPUS" "${APPS[@]}" << "PYEOF"
import sys, pathlib, re, math

outdir = pathlib.Path(sys.argv[1])
cpus = sys.argv[2].split()
apps = sys.argv[3:]
configs = ["base", "r9_3cyc", "r6_2cyc", "r3_1cyc", "r0_0cyc"]

def parse_run(cpu, a, clabel):
    rdir = outdir / f"m5_{cpu}_{a}_{clabel}"
    term = (rdir / "board.platform.terminal").read_text(errors="replace").replace("\r", "") if (rdir / "board.platform.terminal").exists() else ""
    stats = (rdir / "stats.txt").read_text(errors="replace") if (rdir / "stats.txt").exists() else ""
    mode = "raw" if clabel == "base" else "crypdom"
    ok = f"=== APP_DONE {a} {mode} ===" in term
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
    print(f"\n==================== gem5 {cpu.upper()}CPU 6 Real-World Apps (1 GHz, 16K/64K/256K, 2GiB DDR3-1600) ====================")
    print(f"{'App':<12} {'BaseCyc(M)':>11} {'BaseInst(M)':>12} {'BaseIPC':>8} {'3-cyc(r9)':>10} {'2-cyc(r6)':>10} {'1-cyc(r3)':>10} {'0-cyc(r0)':>10} {'dInst%(r9)':>11}")
    ratios = {c: [] for c in configs[1:]}
    inst_ratios = []
    for a in apps:
        res = {c: parse_run(cpu, a, c) for c in configs}
        base = res["base"]
        if not base["ok"] or base["cyc"] <= 0:
            print(f"{a:<12}   [FAILED base]")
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
        print(f"{a:<12} {base['cyc']/1e6:>11.2f} {base['insts']/1e6:>12.2f} {base['ipc']:>8.3f} {cells[0]} {cells[1]} {cells[2]} {cells[3]} {di_s}")
    gm_cells = []
    for c in configs[1:]:
        if ratios[c]:
            gm = (math.prod(ratios[c]) ** (1.0 / len(ratios[c])) - 1.0) * 100.0
            gm_cells.append(f"{gm:+9.2f}%")
        else:
            gm_cells.append(f"{'N/A':>10}")
    gm_i = f"{(math.prod(inst_ratios)**(1.0/len(inst_ratios))-1.0)*100.0:+10.2f}%" if inst_ratios else f"{'N/A':>11}"
    print("-" * 92)
    n_gm = len(ratios["r9_3cyc"])
    gm_lbl = f"GEOMEAN({n_gm})"
    print(f"{gm_lbl:<12} {'':>11} {'':>12} {'':>8} {gm_cells[0]} {gm_cells[1]} {gm_cells[2]} {gm_cells[3]} {gm_i}")
PYEOF
