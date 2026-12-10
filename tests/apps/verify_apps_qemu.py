#!/usr/bin/env python3
import os, pty, select, sys, time

root = "/home/zyy/sigriscv/riscv-spike-sdk-new"
cmd = [
    f"{root}/toolchain/bin/qemu-system-riscv64",
    "-M", "virt", "-cpu", "rv64,xcrypdom=true,crypdom-trace-faults=true",
    "-m", "2048", "-smp", "1", "-nographic",
    "-bios", f"{root}/build/opensbi/platform/generic/firmware/fw_jump.elf",
    "-kernel", f"{root}/rootfs/freebsd_sysroot/boot/kernel/kernel",
    "-append", "-s",
    "-drive", f"if=none,file={root}/rootfs/freebsd_sysroot.img,id=rootdisk,format=raw,snapshot=on",
    "-device", "virtio-blk-device,drive=rootdisk",
    "-drive", f"if=none,file={root}/rootfs/bench.img,id=benchdisk,format=raw,snapshot=on",
    "-device", "virtio-blk-device,drive=benchdisk",
    "-device", "virtio-rng-pci",
]

modes = sys.argv[1:] if len(sys.argv) > 1 else ["raw", "crypdom"]

commands = [
    "mount -u -w /",
    "mount -t tmpfs -o size=512M tmpfs /tmp",
    "mkdir -p /bench && mount -t ufs -o ro /dev/vtbd1p1 /bench",
    "export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin",
    "mkdir -p /tmp/g4x",
    "/bench/spec2006/403.gcc/raw_gcc /bench/spec2006/403.gcc/data/tiny/input/matrix_mul_4x.in -o /tmp/g4x/raw.s; echo RC_GCC_RAW=$?",
    "/bench/spec2006/403.gcc/crypdom_gcc /bench/spec2006/403.gcc/data/tiny/input/matrix_mul_4x.in -o /tmp/g4x/cd.s; echo RC_GCC_CD=$?",
    "cmp /tmp/g4x/raw.s /tmp/g4x/cd.s; echo RC_GCC_CMP=$? BYTES=$(wc -c < /tmp/g4x/raw.s)",
    "rm -rf /tmp/g4x",
]

for m in modes:
    commands += [
        f"(cd /bench/app/zstd/{m} && ./zstd 1); echo RESULT zstd {m} rc=$?",
        f"(cd /bench/app/lua/{m} && ./lua workload.lua 2); echo RESULT lua_smoke {m} rc=$?",
        f"(cd /bench/app/lua/{m} && ./lua complex-workload.lua); echo RESULT lua_scaled {m} rc=$?",
        f"(cd /bench/app/sqlite/{m} && ./sqlite 20); echo RESULT sqlite_smoke {m} rc=$?",
        f"(cd /bench/app/sqlite/{m} && ./sqlite 2000); echo RESULT sqlite_scaled {m} rc=$?",
        f"(cd /bench/app/libxml2/{m} && ./libxml2 200 1); echo RESULT libxml2_smoke {m} rc=$?",
        f"(cd /bench/app/libxml2/{m} && ./libxml2 2000 2); echo RESULT libxml2_scaled {m} rc=$?",
        f"(cd /bench/app/git/{m} && /bin/sh ./workload.sh 16 1); echo RESULT git_smoke {m} rc=$?",
        f"(cd /bench/app/git/{m} && /bin/sh ./scan-workload.sh); echo RESULT git_scaled {m} rc=$?",
        f"(cd /bench/app/nginx/{m} && /bin/sh ./workload.sh 20); echo RESULT nginx_smoke {m} rc=$?",
        f"(cd /bench/app/nginx/{m} && /bin/sh ./workload-http.sh 200); echo RESULT nginx_scaled {m} rc=$?",
    ]
commands.append("echo ALL_QEMU_APPS_DONE")

pid, fd = pty.fork()
if pid == 0:
    os.execv(cmd[0], cmd)

buf = b""
stage = 0
cmd_idx = 0
t0 = time.time()
full_log = []

def send(s):
    d = (s + "\n").encode()
    for i in range(0, len(d), 16):
        os.write(fd, d[i:i+16])
        time.sleep(0.01)

while time.time() - t0 < 420:
    r, _, _ = select.select([fd], [], [], 1.0)
    if not r:
        continue
    try:
        c = os.read(fd, 4096)
    except OSError:
        break
    if not c:
        break
    buf += c
    full_log.append(c.decode("utf-8", errors="replace"))
    if stage == 0 and b"Enter full pathname" in buf:
        os.write(fd, b"\n")
        stage = 1
        buf = b""
    elif stage >= 1 and (b"root@:~ # " in buf[-32:] or b"\n# " in buf[-16:]):
        if cmd_idx < len(commands):
            send(commands[cmd_idx])
            cmd_idx += 1
            buf = b""
        else:
            break
    if b"ALL_QEMU_APPS_DONE" in buf:
        break

try:
    os.kill(pid, 9)
except OSError:
    pass

out = "".join(full_log)
open(f"{root}/build/qemu_apps_verify.log", "w").write(out)
fails = 0
for line in out.splitlines():
    s = line.strip()
    if any(k in s for k in ("RESULT ", "RC_GCC", "APP_OK", "APP_SERVER_RSS", "CRYPDOM", "SIG", "Fault", "Segmentation", "Bus error", "Abort", "Assertion", "ALL_QEMU")):
        if not s.startswith("root@:~ #"):
            print(s)
            if s.startswith("RESULT ") and not s.endswith("rc=0"):
                fails += 1
            if s.startswith("RC_GCC_") and "=0" not in s:
                fails += 1
sys.exit(1 if fails else 0)
