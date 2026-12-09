#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
exec python3 - "$ROOT" << "PY"
import os, pty, select, sys, time

root = sys.argv[1]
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

pid, fd = pty.fork()
if pid == 0:
    os.execv(cmd[0], cmd)

buf = b""
stage = 0
t0 = time.time()
exit_rc = 1

while time.time() - t0 < 300:
    r, _, _ = select.select([fd], [], [], 1.0)
    if not r:
        continue
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    buf += data
    if stage == 0 and (b"Enter full pathname of shell" in buf or b"or RETURN for /bin/sh" in buf):
        os.write(fd, b"\n")
        stage = 1
        buf = b""
    elif stage == 1 and b"# " in buf:
        for ln in [
            "mount -uw /",
            "mount -o rw /dev/vtbd1p1 /bench",
            "sh /bench/spec2006/verify_all_10.sh; echo VERIFY_EXIT_CODE=$?",
            "printf \"QEMU_VERIFY_%s\\n\" COMPLETE",
        ]:
            os.write(fd, (ln + "\n").encode())
            time.sleep(0.05)
        stage = 2
        buf = b""
    elif stage == 2:
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
        if b"QEMU_VERIFY_COMPLETE" in buf:
            if b"VERIFY_EXIT_CODE=0" in buf:
                exit_rc = 0
            time.sleep(0.3)
            break

try:
    os.kill(pid, 9)
except OSError:
    pass
sys.exit(exit_rc)
PY
