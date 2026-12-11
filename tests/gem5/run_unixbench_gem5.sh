#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG="$ROOT/toolchain/bin/clang"
GEM5="$ROOT/toolchain/bin/gem5.opt"
FBSD_CFG="$ROOT/repo/gem5/configs/crypdom/freebsd.py"
SYSROOT="$ROOT/rootfs/freebsd_sysroot"
UB_SRC="$ROOT/benchmark/unixbench/UnixBench/src"
CKPT_CPT="$(find "$ROOT/build/gem5_ckpt/freebsd_postboot" -maxdepth 1 -type d -name 'cpt.*' | head -n 1)"
OUTDIR="${UB_OUTDIR:-$ROOT/build/tests/gem5/unixbench_1ghz}"
BENCH_G5="$ROOT/rootfs/bench/unixbench/gem5_1ghz"

if [ -z "$CKPT_CPT" ]; then
  echo "[FAIL] FreeBSD post-boot checkpoint not found! Run tests/gem5/run_m10_gate.sh first."
  exit 1
fi

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR/scripts" "$OUTDIR/src" "$BENCH_G5/raw" "$BENCH_G5/crypdom"

BASE_COMMON="-target riscv64-unknown-freebsd16 --sysroot=$SYSROOT -B$ROOT/toolchain/bin -mno-relax -menable-experimental-extensions -mabi=lp64d -falign-functions=32 -falign-loops=32 ${CRYPDOM_SCHED_FLAGS:-} -fuse-ld=lld --ld-path=$ROOT/toolchain/bin/ld.lld -Wno-error -O1"
RAW_FLAGS="$BASE_COMMON -march=rv64imafdc_zifencei_zicsr"
CD_FLAGS="$BASE_COMMON -march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role"

echo "=== [1/4] Build run_timed_ms helper & 1GHz-scaled whetstone/execl/fstime ==="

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
"$CLANG" $RAW_FLAGS -O2 "$OUTDIR/src/run_timed_ms.c" -o "$BENCH_G5/run_timed_ms"

# Create 1GHz gem5-scaled copies of whets.c, execl.c, fstime.c (originals untouched)
python3 - "$UB_SRC" "$OUTDIR/src" <<'PYEOF'
import sys, pathlib

src_dir = pathlib.Path(sys.argv[1])
out_dir = pathlib.Path(sys.argv[2])

# 1. whets.c: skip calibrate loop & run exact fixed 3 passes (x 100) = ~25M cycles at 1 GHz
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

# 2. execl.c: stop cleanly after exactly 25 execl() iterations (~35M cycles at 1 GHz)
execl = (src_dir / "execl.c").read_text()
old_e = "if (this_time - start_time >= duration) { /* time has run out */"
new_e = "if (iter >= (unsigned long)duration) { /* fixed iters for 1GHz gem5 */"
assert old_e in execl, "execl.c patch anchor not found"
(out_dir / "execl_g5.c").write_text(execl.replace(old_e, new_e, 1))

# 3. fstime.c: skip 4x sleep(2) settle waits and use setitimer(ITIMER_REAL, timeSecs ms)
fstime = (src_dir / "fstime.c").read_text()
fstime = "#include <sys/time.h>\n" + fstime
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

echo "=== [3/4] Launch 88 gem5 runs in parallel (11 workloads x 2 CPUs x 4 configs) ==="
# Workload definitions: name|kind|cmd_template (D=/bench/unixbench/<mode>, G=/bench/unixbench/gem5_1ghz/<mode>)
WORKLOADS=(
  "dhrystone|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 40 \$D/dhry2reg 10"
  "whetstone|fixed|\$G/whetstone-double"
  "arithoh|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 40 \$D/arithoh 10"
  "hanoi|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 40 \$D/hanoi 10"
  "execl|fixed|export UB_BINDIR=\$G; \$G/execl 20"
  "fstime|fstime|mkdir -p /tmp/ub && \$G/fstime -c -t 25 -d /tmp/ub -b 1024 -m 2000"
  "fsdisk|fstime|mkdir -p /tmp/ub && \$G/fstime -c -t 25 -d /tmp/ub -b 4096 -m 8000"
  "fsbuffer|fstime|mkdir -p /tmp/ub && \$G/fstime -c -t 25 -d /tmp/ub -b 256 -m 500"
  "context|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 40 \$D/context1 10"
  "spawn|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 60 \$D/spawn 10"
  "syscall|timed|/bench/unixbench/gem5_1ghz/run_timed_ms 40 \$D/syscall 10"
)

# Configs: label|mode|gem5_extra_flags
CONFIGS=(
  "base|raw|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 0"
  "r9_3cyc|crypdom|--crypdom --crypdom-rounds 9 --crypdom-dec-latency 3"
  "r6_2cyc|crypdom|--crypdom --crypdom-rounds 6 --crypdom-dec-latency 2"
  "r3_1cyc|crypdom|--crypdom --crypdom-rounds 3 --crypdom-dec-latency 1"
)

pids=()
for wspec in "${WORKLOADS[@]}"; do
  IFS='|' read -r wname wkind wcmd <<< "$wspec"
  for mode in raw crypdom; do
    sc="$OUTDIR/scripts/${wname}_${mode}.sh"
    D="/bench/unixbench/$mode"
    G="/bench/unixbench/gem5_1ghz/$mode"
    expanded_cmd="${wcmd//\$D/$D}"
    expanded_cmd="${expanded_cmd//\$G/$G}"
    cat > "$sc" <<EOF
#!/bin/sh
set -e
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
echo "=== UB_START $wname $mode ==="
/sbin/m5 resetstats
$expanded_cmd
/sbin/m5 dumpstats
echo "=== UB_DONE $wname $mode ==="
EOF
    chmod +x "$sc"
  done

  for cpu in minor o3; do
    for cspec in "${CONFIGS[@]}"; do
      IFS='|' read -r clabel cmode cflags <<< "$cspec"
      run_dir="$OUTDIR/m5_${cpu}_${wname}_${clabel}"
      (
        timeout 900 "$GEM5" -d "$run_dir" "$FBSD_CFG" \
          --cpu-type "$cpu" --mem-size 512MiB \
          --disk-image "$ROOT/rootfs/freebsd_sysroot.img" \
          --bench-image "$ROOT/rootfs/bench.img" \
          --restore-checkpoint "$CKPT_CPT" \
          --readfile "$OUTDIR/scripts/${wname}_${cmode}.sh" \
          $cflags > "$OUTDIR/${cpu}_${wname}_${clabel}.stdout" 2> "$OUTDIR/${cpu}_${wname}_${clabel}.stderr"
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

echo "=== [4/4] Parse & Summarize Results ==="
python3 - "$OUTDIR" <<'PYEOF'
import sys, pathlib, re, math

outdir = pathlib.Path(sys.argv[1])
workloads = [
    ("dhrystone", "timed"),
    ("whetstone", "fixed"),
    ("arithoh",   "timed"),
    ("hanoi",     "timed"),
    ("execl",     "fixed"),
    ("fstime",    "fstime"),
    ("fsdisk",    "fstime"),
    ("fsbuffer",  "fstime"),
    ("context",   "timed"),
    ("spawn",     "timed"),
    ("syscall",   "timed"),
]
configs = ["base", "r9_3cyc", "r6_2cyc", "r3_1cyc"]

def parse_run(cpu, wname, wkind, clabel):
    rdir = outdir / f"m5_{cpu}_{wname}_{clabel}"
    term = (rdir / "board.platform.terminal").read_text(errors="replace").replace("\r", "") if (rdir / "board.platform.terminal").exists() else ""
    stats = (rdir / "stats.txt").read_text(errors="replace") if (rdir / "stats.txt").exists() else ""
    ok = f"=== UB_DONE {wname}" in term
    # Parse first stats dump (the /sbin/m5 dumpstats right after benchmark)
    blk = stats.split("---------- Begin Simulation Statistics ----------")
    sblk = blk[1] if len(blk) > 1 else stats
    def get_stat(pat):
        m = re.search(pat, sblk, re.M)
        return float(m.group(1)) if m else 0.0
    cyc = get_stat(r"^board\.processor\.cores\.core\.numCycles\s+([0-9.eE+-]+)")
    insts = get_stat(r"^board\.processor\.cores\.core\.commitStats0\.numInsts\s+([0-9.eE+-]+)")
    ipc = get_stat(r"^board\.processor\.cores\.core\.ipc\s+([0-9.eE+-]+)")
    sim_sec = get_stat(r"^simSeconds\s+([0-9.eE+-]+)")

    # Extract native performance score
    score = None
    if wkind == "fixed":
        # Lower cycles is better -> score = 1 / cycles
        score = (1.0 / cyc) if cyc > 0 else None
    elif wkind == "timed":
        # Higher COUNT / sim_sec is better
        counts = re.findall(r"COUNT\|([0-9.]+)\|", term)
        el = re.findall(r"ELAPSED_SEC\|([0-9.]+)", term)
        if counts:
            cnt = float(counts[-1])
            denom = float(el[-1]) if el else (sim_sec if sim_sec > 0 else 1.0)
            score = cnt / denom
    elif wkind == "fstime":
        # Last COUNT is copy_score (KBps), matching paper methodology
        counts = re.findall(r"COUNT\|([0-9.]+)\|", term)
        if counts:
            score = float(counts[-1])
    return dict(ok=ok, cyc=cyc, insts=insts, ipc=ipc, sim_sec=sim_sec, score=score)

for cpu in ["minor", "o3"]:
    print(f"\n==================== gem5 {cpu.upper()}CPU (1 GHz, 16K/64K/256K, DDR3-1600) ====================")
    print(f"{'Workload':<12} {'Kind':<6} {'BaseCyc(M)':>10} {'BaseIPC':>8} {'3-cyc(r9)':>10} {'2-cyc(r6)':>10} {'1-cyc(r3)':>10} {'dInst%(r9)':>11}")
    ratios = {c: [] for c in configs[1:]}
    inst_ratios = []
    for wname, wkind in workloads:
        res = {c: parse_run(cpu, wname, wkind, c) for c in configs}
        b = res["base"]
        if not b["ok"] or not b["score"]:
            print(f"{wname:<12} {wkind:<6}   [FAILED base]")
            continue
        cells = []
        for c in configs[1:]:
            r = res[c]
            if r["ok"] and r["score"] and r["score"] > 0:
                ov = (b["score"] / r["score"] - 1.0) * 100.0
                ratios[c].append(b["score"] / r["score"])
                cells.append(f"{ov:+9.2f}%")
            else:
                cells.append(f"{'FAIL':>10}")
        if res["r9_3cyc"]["ok"] and b["insts"] > 0 and wkind == "fixed":
            di = (res["r9_3cyc"]["insts"] / b["insts"] - 1.0) * 100.0
            di_s = f"{di:+10.2f}%"
            inst_ratios.append(res["r9_3cyc"]["insts"] / b["insts"])
        elif res["r9_3cyc"]["ok"] and b["insts"] > 0 and res["r9_3cyc"]["score"] and b["score"]:
            # insts per unit work = (insts / count)
            b_ipw = b["insts"] / (b["score"] * b["sim_sec"]) if b["sim_sec"] > 0 else 0
            r_ipw = res["r9_3cyc"]["insts"] / (res["r9_3cyc"]["score"] * res["r9_3cyc"]["sim_sec"]) if res["r9_3cyc"]["sim_sec"] > 0 else 0
            if b_ipw > 0 and r_ipw > 0:
                di = (r_ipw / b_ipw - 1.0) * 100.0
                di_s = f"{di:+10.2f}%"
                inst_ratios.append(r_ipw / b_ipw)
            else:
                di_s = f"{'N/A':>11}"
        else:
            di_s = f"{'N/A':>11}"
        print(f"{wname:<12} {wkind:<6} {b['cyc']/1e6:>10.2f} {b['ipc']:>8.3f} {cells[0]} {cells[1]} {cells[2]} {di_s}")

    gm_cells = []
    for c in configs[1:]:
        if ratios[c]:
            gm = (math.prod(ratios[c]) ** (1.0 / len(ratios[c])) - 1.0) * 100.0
            gm_cells.append(f"{gm:+9.2f}%")
        else:
            gm_cells.append(f"{'N/A':>10}")
    gm_i = f"{(math.prod(inst_ratios)**(1.0/len(inst_ratios))-1.0)*100.0:+10.2f}%" if inst_ratios else f"{'N/A':>11}"
    print("-" * 86)
    print(f"{'GEOMEAN(11)':<12} {'':<6} {'':>10} {'':>8} {gm_cells[0]} {gm_cells[1]} {gm_cells[2]} {gm_i}")
PYEOF
