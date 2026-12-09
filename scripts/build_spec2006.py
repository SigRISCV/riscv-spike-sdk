#!/usr/bin/env python3
"""Parallel standalone builder for SPEC CPU2006 (10 C benchmarks) under CrypDom / raw."""
import argparse
import concurrent.futures
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path


def compile_one(cc, src, obj, flags):
    obj.parent.mkdir(parents=True, exist_ok=True)
    cmd = [cc, "-c", str(src), "-o", str(obj)] + flags
    res = subprocess.run(cmd, capture_output=True, text=True)
    return src.name, res.returncode, res.stderr


def build_bench(name, info, args, root):
    t0 = time.time()
    src_dir = root / "benchmark/spec2006/benchspec/CPU2006" / name / "src"
    obj_dir = root / "build/spec2006" / args.mode / name / "obj"
    exe_out = root / "build/spec2006" / args.mode / name / f"{args.mode}_{info['exename']}"
    log_dir = root / "build/spec2006" / args.mode / name
    log_dir.mkdir(parents=True, exist_ok=True)

    if args.clean and obj_dir.exists():
        shutil.rmtree(obj_dir)
    obj_dir.mkdir(parents=True, exist_ok=True)

    cflags = shlex.split(args.cflags) + ["-DSPEC_CPU", "-DNDEBUG", "-DSPEC_CPU_LP64", f"-I{src_dir}"]
    if args.mode == "raw":
        cflags += ["-D__raw=", "-D__rand="]
    else:
        # Neutralize legacy SigRISCV __raw type qualifiers in benchmark/spec2006
        # (CrypDom handles argv and libc FILE* automatically without __raw).
        cflags += ["-U__raw", "-D__raw="]
    for f in info["bench_flags"]:
        if f == "-I.":
            continue
        cflags.append(f)

    ldflags = shlex.split(args.ldflags)
    if info["need_math"]:
        ldflags.append("-lm")

    objs = []
    tasks = []
    for rel in info["sources"]:
        src = src_dir / rel
        obj = obj_dir / (rel.replace("/", "__") + ".o")
        objs.append(obj)
        tasks.append((src, obj))

    failures = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = [ex.submit(compile_one, args.cc, s, o, cflags) for s, o in tasks]
        for fut in concurrent.futures.as_completed(futs):
            fname, rc, err = fut.result()
            if rc != 0:
                failures.append((fname, rc, err))

    if failures:
        failures.sort()
        err_log = log_dir / "compile_errors.log"
        with err_log.open("w") as fp:
            for fname, rc, err in failures:
                fp.write(f"=== {fname} (rc={rc}) ===\n{err}\n")
        return {
            "bench": name,
            "ok": False,
            "stage": "compile",
            "failed_files": len(failures),
            "total_files": len(tasks),
            "log": str(err_log),
            "sample": failures[0][2].splitlines()[:20],
            "elapsed": time.time() - t0,
        }

    link_cmd = [args.cc] + [str(o) for o in objs] + ["-o", str(exe_out)] + ldflags
    lres = subprocess.run(link_cmd, capture_output=True, text=True)
    if lres.returncode != 0:
        err_log = log_dir / "link_errors.log"
        err_log.write_text(lres.stderr)
        return {
            "bench": name,
            "ok": False,
            "stage": "link",
            "failed_files": 1,
            "total_files": len(tasks),
            "log": str(err_log),
            "sample": lres.stderr.splitlines()[:25],
            "elapsed": time.time() - t0,
        }

    # Install into rootfs/bench/spec2006/<name>
    inst_dir = root / "rootfs/bench/spec2006" / name
    inst_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(exe_out, inst_dir / f"{args.mode}_{info['exename']}")

    script_src = root / "benchmark/spec2006/scripts" / info["script"]
    if script_src.exists():
        script_dst = inst_dir / f"{args.mode}_{info['script']}"
        shutil.copy2(script_src, script_dst)
        os.chmod(script_dst, 0o755)

    # Ensure data/ is populated (prefer new repo, fallback to legacy SDK data)
    data_dst = inst_dir / "data"
    if not data_dst.exists():
        for cand in [
            root / "benchmark/spec2006/benchspec/CPU2006" / name / "data",
            Path(args.data_root) / name / "data",
        ]:
            if cand.exists():
                shutil.copytree(cand, data_dst, symlinks=True)
                break

    return {
        "bench": name,
        "ok": True,
        "stage": "done",
        "total_files": len(tasks),
        "exe": str(inst_dir / f"{args.mode}_{info['exename']}"),
        "size": exe_out.stat().st_size,
        "elapsed": time.time() - t0,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--mode", required=True, choices=["raw", "crypdom"])
    ap.add_argument("--cc", required=True)
    ap.add_argument("--cflags", required=True)
    ap.add_argument("--ldflags", required=True)
    ap.add_argument("--data-root", default="/home/zyy/sigriscv/riscv-spike-sdk/benchmark/spec2006/benchspec/CPU2006")
    ap.add_argument("--jobs", type=int, default=min(os.cpu_count() or 16, 128))
    ap.add_argument("--clean", action="store_true")
    ap.add_argument("benches", nargs="*")
    args = ap.parse_args()

    root = Path(args.root)
    manifest = json.loads(Path(args.manifest).read_text())
    selected = args.benches if args.benches else list(manifest.keys())

    ok_cnt = 0
    for b in selected:
        if b not in manifest:
            print(f"[ERROR] Unknown benchmark: {b}", file=sys.stderr)
            sys.exit(2)
        r = build_bench(b, manifest[b], args, root)
        if r["ok"]:
            ok_cnt += 1
            print(f"[PASS] {b:16s} ({args.mode:7s}) {r['total_files']:3d} files -> {r['size']//1024:5d} KB  ({r['elapsed']:.1f}s)")
        else:
            print(f"[FAIL] {b:16s} ({args.mode:7s}) stage={r['stage']} failed={r['failed_files']}/{r['total_files']} ({r['elapsed']:.1f}s) log={r['log']}")
            for line in r["sample"][:12]:
                print(f"       {line}")

    print(f"=== SPEC2006 ({args.mode}): {ok_cnt}/{len(selected)} built ===")
    sys.exit(0 if ok_cnt == len(selected) else 1)


if __name__ == "__main__":
    main()
