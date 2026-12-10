#!/usr/bin/env python3
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

ROOT = Path("/home/zyy/sigriscv/riscv-spike-sdk-new")
JULIET = ROOT / "benchmark/juliet-test-suite-c"
CLANG = ROOT / "toolchain/bin/clang"
SYSROOT = ROOT / "rootfs/freebsd_sysroot"
LLD = ROOT / "toolchain/bin/ld.lld"
SUPPORT = JULIET / "testcasesupport"
HARNESS = ROOT / "tests/security/juliet_harness.c"

CWES = [
    ("CWE415_Double_Free", "CWE415"),
    ("CWE416_Use_After_Free", "CWE416"),
    ("CWE562_Return_of_Stack_Variable_Address", "CWE562"),
]

COMMON_CFLAGS = [
    "-target", "riscv64-unknown-freebsd16",
    f"--sysroot={SYSROOT}",
    f"-B{ROOT}/toolchain/bin",
    "-mno-relax", "-menable-experimental-extensions",
    "-mabi=lp64d", "-O0", "-g", "-fno-stack-protector",
    "-Wno-everything",
    f"-I{SUPPORT}",
    "-DINCLUDEMAIN",
]
COMMON_LDFLAGS = [
    "-target", "riscv64-unknown-freebsd16",
    f"--sysroot={SYSROOT}",
    f"-B{ROOT}/toolchain/bin",
    "-mno-relax", "-menable-experimental-extensions",
    "-mabi=lp64d", "-fuse-ld=lld", f"--ld-path={LLD}",
]

def mode_flags(mode):
    if mode == "raw":
        arch = ["-march=rv64imafdc_zifencei_zicsr"]
        return COMMON_CFLAGS + arch, COMMON_LDFLAGS + arch
    else:
        arch = [
            "-march=rv64imafdc_zifencei_zicsr_xcrypdom0p1",
            "-mcrypdom", "-mcrypdom-spill=ptr-only",
            "-mcrypdom-protect-data=rand-only", "-mcrypdom-fid-mode=role",
        ]
        return COMMON_CFLAGS + ["-D__CRYPDOM__"] + arch, COMMON_LDFLAGS + arch

def instrument_bad_source(cwe_tag, src_text):
    inc = "#include \"std_testcase.h\""
    if cwe_tag == "CWE415":
        hdr = (
            inc + "\n"
            "extern void *juliet_bad_malloc(size_t);\n"
            "extern void juliet_bad_free(void *);\n"
            "extern int juliet_always_true(void);\n"
            "#define malloc juliet_bad_malloc\n"
            "#define free juliet_bad_free\n"
            "#define globalReturnsTrueOrFalse juliet_always_true\n"
        )
        return src_text.replace(inc, hdr, 1)
    if cwe_tag == "CWE416":
        hdr = (
            inc + "\n"
            "extern void *juliet_bad_malloc(size_t);\n"
            "extern void juliet_bad_free(void *);\n"
            "extern void juliet_uaf_check(const void *);\n"
            "extern int juliet_always_true(void);\n"
            "#define malloc juliet_bad_malloc\n"
            "#define free juliet_bad_free\n"
            "#define globalReturnsTrueOrFalse juliet_always_true\n"
        )
        s = src_text
        s = re.sub(r"\bprintIntLine\(data\[0\]\);", "juliet_uaf_check(data); printIntLine(data[0]);", s)
        s = re.sub(r"\bprintLongLine\(data\[0\]\);", "juliet_uaf_check(data); printLongLine(data[0]);", s)
        s = re.sub(r"\bprintLongLongLine\(data\[0\]\);", "juliet_uaf_check(data); printLongLongLine(data[0]);", s)
        s = re.sub(r"\bprintStructLine\(&data\[0\]\);", "juliet_uaf_check(data); printStructLine(&data[0]);", s)
        s = re.sub(r"\bprintLine\(data\);", "juliet_uaf_check(data); printLine(data);", s)
        s = re.sub(r"\bprintWLine\(data\);", "juliet_uaf_check(data); printWLine(data);", s)
        s = re.sub(r"\bprintLine\(reversedString\);", "juliet_uaf_check(reversedString); printLine(reversedString);", s)
        return s.replace(inc, hdr, 1)
    if cwe_tag == "CWE562":
        hdr = (
            inc + "\n"
            "struct juliet_slot { void (*cb)(void); };\n"
            "extern void juliet_cwe562_reuse_frame(void);\n"
            "extern void juliet_cwe562_report(void);\n"
        )
        call = (
            "{ const char *__cd_esc = helperBad(); juliet_cwe562_reuse_frame(); "
            "uintptr_t __cd_m = (uintptr_t)__cd_esc & 7U; "
            "const struct juliet_slot *__cd_s = (const struct juliet_slot *)(__cd_esc + (__cd_m ? 8U - __cd_m : 0U)); "
            "__cd_s->cb(); juliet_cwe562_report(); }"
        )
        s = src_text.replace("printLine(helperBad());", call)
        return s.replace(inc, hdr, 1)
    return src_text

def collect_targets():
    targets = []
    pat = re.compile(r"^(CWE[0-9]+_.+__.+_[0-9][0-9])")
    for cwe_dir, cwe_tag in CWES:
        base = JULIET / "testcases" / cwe_dir
        groups = {}
        for f in sorted(base.rglob("*.c")):
            if "w32" in f.name:
                continue
            m = pat.match(f.name)
            if not m:
                continue
            key = (f.parent, m.group(1))
            groups.setdefault(key, []).append(f)
        for (_, name), files in sorted(groups.items()):
            targets.append((cwe_tag, name, files))
    return targets

def main():
    t0 = time.time()
    targets = collect_targets()
    print(f"Collected {len(targets)} Juliet C testcases:", flush=True)
    for _, tag in CWES:
        print(f"  {tag}: {sum(1 for t in targets if t[0] == tag)}", flush=True)

    obj_dir = ROOT / "build/tests/security/juliet_obj"
    src_dir = ROOT / "build/tests/security/juliet_bad_src"
    out_root = ROOT / "rootfs/bench/juliet"
    shutil.rmtree(obj_dir, ignore_errors=True)
    shutil.rmtree(src_dir, ignore_errors=True)
    shutil.rmtree(out_root, ignore_errors=True)
    obj_dir.mkdir(parents=True)
    src_dir.mkdir(parents=True)

    support_objs = {}
    harness_objs = {}
    for mode in ("raw", "crypdom"):
        cf, _ = mode_flags(mode)
        io_o = obj_dir / f"io_{mode}.o"
        subprocess.run([str(CLANG), *cf, "-c", str(SUPPORT / "io.c"), "-o", str(io_o)], check=True)
        support_objs[mode] = io_o
        for _, tag in CWES:
            ho = obj_dir / f"harness_{tag}_{mode}.o"
            subprocess.run([str(CLANG), *cf, f"-DJULIET_MODE_{tag}", "-c", str(HARNESS), "-o", str(ho)], check=True)
            harness_objs[(tag, mode)] = ho

    jobs = []
    for tag, name, files in targets:
        gout = out_root / "crypdom" / tag / "good" / f"{name}-good"
        gout.parent.mkdir(parents=True, exist_ok=True)
        jobs.append(("good", "crypdom", tag, name, files, gout))

        ext_files = []
        for f in files:
            ef = src_dir / tag / name / f.name
            ef.parent.mkdir(parents=True, exist_ok=True)
            ef.write_text(instrument_bad_source(tag, f.read_text(errors="replace")))
            ext_files.append(ef)
        for mode in ("raw", "crypdom"):
            bout = out_root / mode / tag / "bad" / f"{name}-bad"
            bout.parent.mkdir(parents=True, exist_ok=True)
            jobs.append(("bad", mode, tag, name, ext_files, bout))

    def build_one(job):
        kind, mode, tag, name, files, out_bin = job
        cf, lf = mode_flags(mode)
        extra = ["-DOMITBAD"] if kind == "good" else ["-DOMITGOOD"]
        cmd = [str(CLANG), *cf, *extra, *[str(f) for f in files], str(support_objs[mode])]
        if kind == "bad":
            cmd.append(str(harness_objs[(tag, mode)]))
        cmd += [*lf, "-lm", "-o", str(out_bin)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            return (job, res.stderr)
        return None

    fails = []
    with ThreadPoolExecutor(max_workers=64) as ex:
        for r in ex.map(build_one, jobs):
            if r is not None:
                fails.append(r)

    print(f"Built {len(jobs) - len(fails)}/{len(jobs)} Juliet binaries in {time.time()-t0:.1f}s (failures: {len(fails)})", flush=True)
    for job, err in fails[:5]:
        print("FAIL:", job[0], job[1], job[3], err[:400], flush=True)
    sys.exit(1 if fails else 0)

if __name__ == "__main__":
    main()
