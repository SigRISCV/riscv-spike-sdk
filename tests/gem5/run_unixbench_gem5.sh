#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG="$ROOT/toolchain/bin/clang"
GEM5="$ROOT/toolchain/bin/gem5.opt"
FBSD_CFG="$ROOT/repo/gem5/configs/crypdom/freebsd.py"
SYSROOT="$ROOT/rootfs/freebsd_sysroot"
UB_SRC="$ROOT/benchmark/unixbench/UnixBench/src"
CKPT_DIR="$ROOT/build/gem5_ckpt/freebsd_postboot_2g"
OUTDIR="${UB_OUTDIR:-$ROOT/build/tests/gem5/unixbench_o3}"
BENCH_G5="$ROOT/rootfs/bench/unixbench/gem5_1ghz"

CPUS="${UB_CPUS:-o3}"
WINDOWS="${UB_WINDOWS:-7}"
MAXJOBS="${UB_MAXJOBS:-48}"
SKIP_BUILD="${UB_SKIP_BUILD:-0}"

while [ $# -gt 0 ]; do
  case "$1" in
    --cpu) CPUS="$2"; shift 2 ;;
    --outdir) OUTDIR="$2"; shift 2 ;;
    --windows) WINDOWS="$2"; shift 2 ;;
    --maxjobs) MAXJOBS="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

CKPT_CPT="$(ls -d "$CKPT_DIR"/cpt.* 2>/dev/null | sort | tail -n 1 || true)"
if [ -z "$CKPT_CPT" ]; then
  echo "[FAIL] 2GiB FreeBSD post-boot checkpoint not found in $CKPT_DIR!" >&2
  exit 1
fi

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR/scripts" "$OUTDIR/src" "$BENCH_G5/raw" "$BENCH_G5/crypdom"

# Unified compile flags matching mk/toolchain.mk, mk/benchmarks.mk, SPEC CPU2006, and 6 Apps
BASE_COMMON="-target riscv64-unknown-freebsd16 --sysroot=$SYSROOT -B$ROOT/toolchain/bin -mno-relax -menable-experimental-extensions -mabi=lp64d -falign-functions=32 -falign-loops=32 ${CRYPDOM_SCHED_FLAGS:-} -fuse-ld=lld --ld-path=$ROOT/toolchain/bin/ld.lld -Wno-error -O2 -g"
RAW_FLAGS="$BASE_COMMON -march=rv64imafdc_zifencei_zicsr"
CD_FLAGS="$BASE_COMMON -march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role"

if [ "$SKIP_BUILD" != "1" ]; then
  echo "=== [1/4] Build run_timed_ms helper & 1GHz-scaled whetstone/execl/fstime (-O2 -falign-functions=32 -falign-loops=32) ==="

  cat > "$OUTDIR/src/run_timed_ms.c" <<'EOF'
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "Usage: %s <ms> <prog> [args...]\n", argv[0]);
        return 2;
    }
    long ms = atol(argv[1]);
    struct timespec t0, t1, req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (ms % 1000) * 1000000L;

    clock_gettime(CLOCK_MONOTONIC, &t0);
    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        return 1;
    }
    if (pid == 0) {
        execv(argv[2], &argv[2]);
        perror("execv");
        _exit(127);
    }
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
    kill(pid, SIGALRM);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double elapsed = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
    fprintf(stderr, "ELAPSED_SEC|%.6f\n", elapsed);
    return WIFEXITED(st) ? WEXITSTATUS(st) : 1;
}
EOF
  "$CLANG" $RAW_FLAGS "$OUTDIR/src/run_timed_ms.c" -o "$BENCH_G5/run_timed_ms"

  python3 - "$UB_SRC" "$OUTDIR/src" <<'PYEOF'
import sys, pathlib

src_dir = pathlib.Path(sys.argv[1])
out_dir = pathlib.Path(sys.argv[2])

whets = (src_dir / "whets.c").read_text()
old_w = """  printf("Calibrate\\n");
  do"""
new_w = """  xtra = 3;
  calibrate = 0;
  TimeUsed = 0;
  whetstones(xtra, x100, calibrate);
  mwips = (TimeUsed > 0) ? (float)(xtra) * (float)(x100) / (10.0 * TimeUsed) : 0.0f;
  printf("MWIPS %.6f TIME %.6f\\n", mwips, TimeUsed);
  return 0;
  printf("Calibrate\\n");
  do"""
assert old_w in whets, "whets.c patch anchor not found"
(out_dir / "whets_g5.c").write_text(whets.replace(old_w, new_w, 1))

execl = (src_dir / "execl.c").read_text()
old_e = "if (this_time - start_time >= duration) { /* time has run out */"
new_e = "if (iter >= (unsigned long)duration) { /* fixed iters for 1GHz gem5 */"
assert old_e in execl, "execl.c patch anchor not found"
(out_dir / "execl_g5.c").write_text(execl.replace(old_e, new_e, 1))

fstime = "#include <sys/time.h>\n" + (src_dir / "fstime.c").read_text()
fstime = fstime.replace("sleep(2);", "/* gem5_1ghz: skip sleep(2) */")
fstime = fstime.replace("sleep(1);", "/* gem5_1ghz: skip sleep(1) */")
fstime = fstime.replace(
    "alarm(timeSecs);",
    "{ struct itimerval _it = {{0,0},{timeSecs/1000,(timeSecs%1000)*1000}}; setitimer(ITIMER_REAL, &_it, NULL); }",
)
(out_dir / "fstime_g5.c").write_text(fstime)
PYEOF

  for mode in raw crypdom; do
    if [ "$mode" = "raw" ]; then FL="$RAW_FLAGS"; else FL="$CD_FLAGS"; fi
    "$CLANG" $FL -I"$UB_SRC" -DTIME -DDP -DGTODay -DUNIXBENCH "$OUTDIR/src/whets_g5.c" -lm -o "$BENCH_G5/$mode/whetstone-double"
    "$CLANG" $FL -I"$UB_SRC" -DTIME "$OUTDIR/src/execl_g5.c" -o "$BENCH_G5/$mode/execl"
    "$CLANG" $FL -I"$UB_SRC" -DTIME "$OUTDIR/src/fstime_g5.c" -o "$BENCH_G5/$mode/fstime"
  done

  echo "=== [2/4] Pack bench.img ==="
  make -C "$ROOT" bench-image > /dev/null
else
  echo "=== [1-2/4] Skipping gem5_1ghz rebuild & bench-image (--skip-build) ==="
fi

echo "=== [3/4] Launch gem5 UnixBench runs (CPUS='$CPUS', WINDOWS=$WINDOWS, MAXJOBS=$MAXJOBS) ==="

if [ "$WINDOWS" = "1" ]; then
  W_TIMED="45"
  W_SPAWN="60"
  W_FS="30"
elif [ "$WINDOWS" = "5" ]; then
  W_TIMED="30 40 45 50 55"
  W_SPAWN="40 50 60 70 80"
  W_FS="20 25 30 35 40"
else
  # Default 7-window median (all 11 workloads 100% complete without timeout)
  W_TIMED="35 40 45 50 55 60 65"
  W_SPAWN="40 50 60 70 80 90 100"
  W_FS="20 25 30 35 40 45 50"
fi

CONFIGS=(
  "base|raw|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 0"
  "r9_3cyc|crypdom|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 3"
  "r6_2cyc|crypdom|--crypdom --crypdom-rounds 6 --crypdom-dec-latency 2"
  "r3_1cyc|crypdom|--crypdom --crypdom-rounds 3 --crypdom-dec-latency 1"
  "r0_0cyc|crypdom|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 0"
)

JOBS=0
launch_job() {
  local cpu="$1" tag="$2" sc="$3" cflags="$4"
  timeout 900 "$GEM5" -d "$OUTDIR/m5_${cpu}_${tag}" "$FBSD_CFG" \
    --cpu-type "$cpu" --mem-size 2GiB \
    --disk-image "$ROOT/rootfs/freebsd_sysroot.img" \
    --bench-image "$ROOT/rootfs/bench.img" \
    --restore-checkpoint "$CKPT_CPT" \
    --readfile "$sc" $cflags > "$OUTDIR/${cpu}_${tag}.stdout" 2> "$OUTDIR/${cpu}_${tag}.stderr" &
  JOBS=$((JOBS + 1))
  if [ "$JOBS" -ge "$MAXJOBS" ]; then
    wait -n || true
    JOBS=$((JOBS - 1))
  fi
}

run_case() {
  local tag="$1" cmd_raw="$2" cmd_cd="$3"
  for mode in raw crypdom; do
    local sc="$OUTDIR/scripts/${tag}_${mode}.sh"
    local cmd="$cmd_raw"
    [ "$mode" = "crypdom" ] && cmd="$cmd_cd"
    cat > "$sc" <<EOF
#!/bin/sh
set -e
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
echo "=== UB_START $tag $mode ==="
/sbin/m5 resetstats
$cmd
/sbin/m5 dumpstats
echo "=== UB_DONE $tag $mode ==="
/sbin/m5 exit
EOF
    chmod +x "$sc"
  done
  for cpu in $CPUS; do
    for cspec in "${CONFIGS[@]}"; do
      IFS='|' read -r clabel cmode cflags <<< "$cspec"
      launch_job "$cpu" "${tag}_${clabel}" "$OUTDIR/scripts/${tag}_${cmode}.sh" "$cflags"
    done
  done
}

D_RAW="/bench/unixbench/raw"
D_CD="/bench/unixbench/crypdom"
G_RAW="/bench/unixbench/gem5_1ghz/raw"
G_CD="/bench/unixbench/gem5_1ghz/crypdom"
TM="/bench/unixbench/gem5_1ghz/run_timed_ms"

run_case "whetstone" "$G_RAW/whetstone-double" "$G_CD/whetstone-double"
run_case "execl"     "export UB_BINDIR=$G_RAW; $G_RAW/execl 20" "export UB_BINDIR=$G_CD; $G_CD/execl 20"

for w in $W_TIMED; do
  run_case "dhrystone_${w}" "$TM $w $D_RAW/dhry2reg 10" "$TM $w $D_CD/dhry2reg 10"
  run_case "arithoh_${w}"   "$TM $w $D_RAW/arithoh 10"  "$TM $w $D_CD/arithoh 10"
  run_case "hanoi_${w}"     "$TM $w $D_RAW/hanoi 10"    "$TM $w $D_CD/hanoi 10"
  run_case "context_${w}"   "$TM $w $D_RAW/context1 10" "$TM $w $D_CD/context1 10"
  run_case "syscall_${w}"   "$TM $w $D_RAW/syscall 10"  "$TM $w $D_CD/syscall 10"
done
for w in $W_SPAWN; do
  run_case "spawn_${w}"     "$TM $w $D_RAW/spawn 10"    "$TM $w $D_CD/spawn 10"
done
for t in $W_FS; do
  run_case "fstime_${t}"    "mkdir -p /tmp/ub && $G_RAW/fstime -c -t $t -d /tmp/ub -b 1024 -m 2000" "mkdir -p /tmp/ub && $G_CD/fstime -c -t $t -d /tmp/ub -b 1024 -m 2000"
  run_case "fsdisk_${t}"    "mkdir -p /tmp/ub && $G_RAW/fstime -c -t $t -d /tmp/ub -b 4096 -m 8000" "mkdir -p /tmp/ub && $G_CD/fstime -c -t $t -d /tmp/ub -b 4096 -m 8000"
  run_case "fsbuffer_${t}"  "mkdir -p /tmp/ub && $G_RAW/fstime -c -t $t -d /tmp/ub -b 256 -m 500"   "mkdir -p /tmp/ub && $G_CD/fstime -c -t $t -d /tmp/ub -b 256 -m 500"
done

wait
echo "=== [4/4] Parse & Summarize UnixBench Results ==="

python3 - "$OUTDIR" "$CPUS" "$W_TIMED" "$W_SPAWN" "$W_FS" <<'PYEOF'
import math, pathlib, re, statistics, sys

out = pathlib.Path(sys.argv[1])
cpus = sys.argv[2].split()
w_timed = sys.argv[3].split()
w_spawn = sys.argv[4].split()
w_fs = sys.argv[5].split()

def parse_ticks0(d):
    p = d / "stats.txt"
    if not p.exists():
        return None
    ms = re.findall(r"^simTicks\s+(\d+)", p.read_text(errors="ignore"), re.M)
    return float(ms[0]) if ms else None

def parse_count(d):
    p = d / "board.platform.terminal"
    if not p.exists():
        return None
    ms = re.findall(r"COUNT\|([0-9.]+)\|", p.read_text(errors="ignore"))
    return float(ms[-1]) if ms else None

workloads = [
    ("dhrystone", "timed", w_timed),
    ("whetstone", "fixed", None),
    ("arithoh",   "timed", w_timed),
    ("hanoi",     "timed", w_timed),
    ("execl",     "fixed", None),
    ("fstime",    "fstime", w_fs),
    ("fsdisk",    "fstime", w_fs),
    ("fsbuffer",  "fstime", w_fs),
    ("context",   "timed", w_timed),
    ("spawn",     "timed", w_spawn),
    ("syscall",   "timed", w_timed),
]
dist9 = ["dhrystone","whetstone","arithoh","hanoi","execl","fstime","context","spawn","syscall"]
cfgs = ["r9_3cyc", "r6_2cyc", "r3_1cyc", "r0_0cyc"]

for cpu in cpus:
    print(f"\n==================== gem5 {cpu.upper()}CPU UnixBench ({len(w_timed)}-window median) ====================")
    print(f"{'Workload':<12} {'Kind':<7} {'3-cyc(r9)':>10} {'2-cyc(r6)':>10} {'1-cyc(r3)':>10} {'0-cyc(r0)':>10}")
    res = {}
    for wname, wkind, ws in workloads:
        if wkind == "fixed":
            b = parse_ticks0(out / f"m5_{cpu}_{wname}_base")
            xs = [parse_ticks0(out / f"m5_{cpu}_{wname}_{c}") for c in cfgs]
            if b and all(xs):
                ov = [(x - b) / b * 100.0 for x in xs]
                res[wname] = ov
                print(f"{wname:<12} {'fixed':<7} {ov[0]:+9.2f}% {ov[1]:+9.2f}% {ov[2]:+9.2f}% {ov[3]:+9.2f}%")
            else:
                print(f"{wname:<12} {'fixed':<7}   [FAILED]")
        else:
            ovs = {c: [] for c in cfgs}
            for w in ws:
                b = parse_count(out / f"m5_{cpu}_{wname}_{w}_base")
                if not b:
                    continue
                for c in cfgs:
                    v = parse_count(out / f"m5_{cpu}_{wname}_{w}_{c}")
                    if v and v > 0:
                        ovs[c].append((b / v - 1.0) * 100.0)
            if all(ovs[c] for c in cfgs):
                ov = [statistics.median(ovs[c]) for c in cfgs]
                res[wname] = ov
                print(f"{wname:<12} {f'med/{len(ws)}':<7} {ov[0]:+9.2f}% {ov[1]:+9.2f}% {ov[2]:+9.2f}% {ov[3]:+9.2f}%")
            else:
                print(f"{wname:<12} {wkind:<7}   [FAILED]")
    print("-" * 54)
    for lbl, ks in [("GEOMEAN(11)", [w[0] for w in workloads]), ("GEOMEAN(9)", dist9)]:
        if all(k in res for k in ks):
            gm = [(math.prod(1.0 + res[k][i] / 100.0 for k in ks) ** (1.0 / len(ks)) - 1.0) * 100.0 for i in range(4)]
            print(f"{lbl:<12} {'':<7} {gm[0]:+9.2f}% {gm[1]:+9.2f}% {gm[2]:+9.2f}% {gm[3]:+9.2f}%")
PYEOF
