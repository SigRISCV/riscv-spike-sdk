#!/usr/bin/env python3
"""Automated non-interactive QEMU + FreeBSD boot and command verification harness."""

import argparse
import os
import pty
import select
import signal
import subprocess
import sys
import time


def run_boot_test(qemu_bin, bios, kernel, rootfs_img, bench_img, cpu, extra_args, cmd, timeout):
    argv = [
        qemu_bin,
        "-M", "virt",
        "-cpu", cpu,
        "-m", "2048",
        "-nographic",
        "-bios", bios,
        "-kernel", kernel,
        "-append", "-s",
        "-drive", f"if=none,file={rootfs_img},id=rootdisk,format=raw",
        "-device", "virtio-blk-device,drive=rootdisk",
        "-device", "virtio-rng-pci",
    ]
    if bench_img and os.path.exists(bench_img):
        argv += [
            "-drive", f"if=none,file={bench_img},id=benchdisk,format=raw",
            "-device", "virtio-blk-device,drive=benchdisk",
        ]
    if extra_args:
        argv += extra_args

    master_fd, slave_fd = pty.openpty()
    proc = subprocess.Popen(
        argv,
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        close_fds=True,
        preexec_fn=os.setsid,
    )
    os.close(slave_fd)

    buf = b""
    state = "booting"
    start = time.monotonic()
    exit_code = 1

    try:
        while time.monotonic() - start < timeout:
            r, _, _ = select.select([master_fd], [], [], 0.25)
            if master_fd in r:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                buf += chunk

                if state == "booting" and b"Enter full pathname of shell" in buf:
                    os.write(master_fd, b"\n")
                    state = "wait_prompt"
                    buf = b""
                elif state == "wait_prompt" and (b"\n# " in buf or buf.endswith(b"# ")):
                    os.write(
                        master_fd,
                        f'({cmd}); printf "\\n__CRYPDOM_""CMD_RC=%d__\\n" "$?"\n'.encode(),
                    )
                    state = "wait_cmd"
                    buf = b""
                elif state == "wait_cmd" and b"__CRYPDOM_CMD_RC=" in buf:
                    idx = buf.find(b"__CRYPDOM_CMD_RC=")
                    tail = buf[idx + len(b"__CRYPDOM_CMD_RC="):]
                    if b"__" in tail:
                        rc_str = tail.split(b"__", 1)[0]
                        exit_code = 0 if rc_str == b"0" else 1
                        os.write(master_fd, b"halt -p\n")
                        state = "halting"
                        time.sleep(0.5)
                        break

            if proc.poll() is not None:
                break
    finally:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=5)
        except Exception:
            pass
        os.close(master_fd)

    return exit_code


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--qemu", required=True)
    p.add_argument("--bios", required=True)
    p.add_argument("--kernel", required=True)
    p.add_argument("--rootfs", required=True)
    p.add_argument("--bench", default="")
    p.add_argument("--cpu", default="rv64")
    p.add_argument("--cmd", default="uname -a")
    p.add_argument("--timeout", type=int, default=120)
    p.add_argument("extra", nargs="*")
    args = p.parse_args()

    rc = run_boot_test(
        args.qemu, args.bios, args.kernel, args.rootfs, args.bench,
        args.cpu, args.extra, args.cmd, args.timeout,
    )
    if rc == 0:
        print("\n[PASS] QEMU + FreeBSD boot verification succeeded.")
    else:
        print("\n[FAIL] QEMU + FreeBSD boot verification failed/timed out.", file=sys.stderr)
    sys.exit(rc)


if __name__ == "__main__":
    main()
