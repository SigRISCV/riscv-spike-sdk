#!/usr/bin/env python3
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CLANG = ROOT / "toolchain/bin/clang"
SYSROOT = ROOT / "rootfs/freebsd_sysroot"
LLD = ROOT / "toolchain/bin/ld.lld"

COMMON_CFLAGS = [
    "-target", "riscv64-unknown-freebsd16",
    f"--sysroot={SYSROOT}",
    f"-B{ROOT}/toolchain/bin",
    "-mno-relax", "-menable-experimental-extensions",
    "-mabi=lp64d", "-O2", "-g",
    "-Wno-error", "-Wno-unused-command-line-argument",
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
        return COMMON_CFLAGS + arch, COMMON_LDFLAGS + arch

def run(cmd, cwd, env=None):
    subprocess.run(list(map(str, cmd)), cwd=cwd, env=env, check=True)

def build_app(app, mode, jobs):
    t0 = time.time()
    cflags, ldflags = mode_flags(mode)
    dest = ROOT / "build/app" / mode / app
    install = ROOT / "rootfs/bench/app" / app / mode
    dest.mkdir(parents=True, exist_ok=True)
    install.mkdir(parents=True, exist_ok=True)
    src = HERE / app
    payload = HERE / "payloads" / app

    if app in ("zstd", "lua", "sqlite"):
        includes = []
        libs = ["-lm"]
        extra_cflags = []
        if app == "lua":
            sources = sorted(p for p in src.glob("*.c") if p.name not in ("onelua.c", "ltests.c"))
            extra_cflags += ["-DLUA_USE_POSIX"]
        elif app == "zstd":
            sources = sorted(p for d in ("common", "compress", "decompress")
                             for p in (src / "lib" / d).glob("*.c"))
            sources.append(payload / "workload.c")
            includes = [src / "lib"]
            extra_cflags += ["-DZSTD_DISABLE_ASM", "-DZSTD_LEGACY_SUPPORT=0"]
        else:
            gen = dest / "generated"
            gen.mkdir(exist_ok=True)
            if not (gen / "sqlite3.c").exists():
                run([src / "configure", "--disable-readline", "--disable-tcl"], gen)
                run(["make", f"-j{jobs}", "sqlite3.c"], gen)
            sources = [gen / "sqlite3.c", payload / "workload.c"]
            includes = [gen]
            extra_cflags += ["-DSQLITE_THREADSAFE=0", "-DSQLITE_OMIT_LOAD_EXTENSION"]
        full_cflags = cflags + extra_cflags + [f"-I{i}" for i in includes]
        objs = [dest / f"{i}-{p.stem}.o" for i, p in enumerate(sources)]
        def comp(pair):
            p, o = pair
            run([CLANG, *full_cflags, "-c", p, "-o", o], dest)
        with ThreadPoolExecutor(max_workers=jobs) as ex:
            list(ex.map(comp, zip(sources, objs)))
        binary = dest / app
        run([CLANG, *ldflags, *objs, *libs, "-o", binary], dest)
        shutil.copy2(binary, install / app)
        for p in payload.iterdir():
            if p.is_file() and p.suffix != ".c":
                shutil.copy2(p, install / p.name)
    else:
        work = dest / "source"
        work.mkdir(parents=True, exist_ok=True)
        run(["rsync", "-a", "--delete", "--exclude=.git", str(src) + "/", str(work) + "/"], dest)
        if app == "git":
            settings = [
                "uname_S=FreeBSD", "uname_M=riscv64", f"CC={CLANG}",
                f"AR={ROOT}/toolchain/bin/llvm-ar",
                "NO_CURL=YesPlease", "NO_EXPAT=YesPlease", "NO_GETTEXT=YesPlease",
                "NO_TCLTK=YesPlease", "NO_PERL=YesPlease", "NO_PYTHON=YesPlease",
                "NO_OPENSSL=YesPlease", "NO_ICONV=YesPlease", "NO_PCRE=YesPlease",
                "NO_PTHREADS=YesPlease", "NO_INSTALL_HARDLINKS=YesPlease", "USE_LIBPCRE2=",
                "CFLAGS=" + shlex.join(cflags),
                "LDFLAGS=" + shlex.join(ldflags),
            ]
            run(["make", f"-j{jobs}", *settings, "git"], work)
            binary = work / "git"
        elif app == "jq":
            env = os.environ.copy()
            env.update(
                CC=str(CLANG),
                CFLAGS=shlex.join(cflags + ["-pthread"]),
                LDFLAGS=shlex.join(ldflags + ["-pthread"]),
                AR=str(ROOT / "toolchain/bin/llvm-ar"),
                RANLIB=str(ROOT / "toolchain/bin/llvm-ranlib"),
            )
            run(["autoreconf", "-fi"], work, env=env)
            run(["./configure", "--host=riscv64-unknown-freebsd", "--disable-docs",
                 "--disable-shared", "--without-oniguruma", "--disable-maintainer-mode"], work, env=env)
            ver = json.loads((HERE / "sources.lock.json").read_text())["jq"]["tag"].removeprefix("jq-")
            run(["make", "clean"], work, env=env)
            run(["make", f"VERSION={ver}", "src/builtin.inc", "src/config_opts.inc", "src/version.h"], work, env=env)
            run(["make", f"-j{jobs}", f"VERSION={ver}", "jq"], work, env=env)
            binary = work / "jq"
        elif app == "nginx":
            env = os.environ.copy()
            env.update(SIGRISCV_CROSS="yes", SIGRISCV_SYSROOT=str(SYSROOT))
            run(["/bin/sh", "auto/configure", "--crossbuild=FreeBSD:16:riscv64",
                 f"--with-cc={CLANG} " + shlex.join(cflags + ldflags),
                 "--with-cc-opt=" + shlex.join(cflags),
                 "--with-ld-opt=" + shlex.join(ldflags),
                 "--prefix=/tmp/app-nginx",
                 "--without-http_rewrite_module", "--without-http_gzip_module",
                 "--without-pcre"], work, env=env)
            run(["make", f"-j{jobs}"], work, env=env)
            binary = work / "objs/nginx"
        shutil.copy2(binary, install / app)
        if payload.exists():
            for p in payload.iterdir():
                if p.is_file() and p.suffix != ".c":
                    shutil.copy2(p, install / p.name)
        if app == "jq":
            records = [{"id": n, "group": n % 16, "value": n % 100, "name": f"record-{n:05d}"} for n in range(10000)]
            (install / "input.json").write_text(json.dumps(records) + "\n")
            (install / "expected.json").write_text("[10000,495000]\n")
        if app == "nginx":
            # Build raw http-client helper used by workload-http.sh
            rcf, rlf = mode_flags("raw")
            hc = ROOT / "build/app/raw/nginx/http-client"
            hc.parent.mkdir(parents=True, exist_ok=True)
            if not hc.exists():
                run([CLANG, *rcf, *rlf, payload / "http-client.c", "-o", hc], dest)
            shutil.copy2(hc, install / "http-client")

    print(f"[PASS] {app:8s} ({mode:7s}) -> {install/app} ({(install/app).stat().st_size//1024} KB, {time.time()-t0:.1f}s)", flush=True)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--modes", default="raw,crypdom")
    ap.add_argument("--apps", default="zstd,lua,sqlite,jq,git,nginx")
    ap.add_argument("--jobs", type=int, default=64)
    args = ap.parse_args()
    for mode in args.modes.split(","):
        for app in args.apps.split(","):
            build_app(app, mode, args.jobs)

if __name__ == "__main__":
    main()
