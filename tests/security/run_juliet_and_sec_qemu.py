#!/usr/bin/env python3
from concurrent.futures import ThreadPoolExecutor
import os, pty, select, time

ROOT = "/home/zyy/sigriscv/riscv-spike-sdk-new"

def run_qemu(mode, timeout_s=300):
    cmd = [
        f"{ROOT}/toolchain/bin/qemu-system-riscv64",
        "-M", "virt", "-cpu", "rv64,xcrypdom=true",
        "-m", "2048", "-smp", "1", "-nographic",
        "-bios", f"{ROOT}/build/opensbi/platform/generic/firmware/fw_jump.elf",
        "-kernel", f"{ROOT}/rootfs/freebsd_sysroot/boot/kernel/kernel",
        "-append", "-s",
        "-drive", f"if=none,file={ROOT}/rootfs/freebsd_sysroot.img,id=rootdisk,format=raw,snapshot=on",
        "-device", "virtio-blk-device,drive=rootdisk",
        "-drive", f"if=none,file={ROOT}/rootfs/bench.img,id=benchdisk,format=raw,snapshot=on",
        "-device", "virtio-blk-device,drive=benchdisk",
        "-device", "virtio-rng-pci",
    ]
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(cmd[0], cmd)
    buf = b""; stage = 0; idx = 0; t0 = time.time(); out = []
    marker = f"=== DONE_{mode} ===".encode()
    cmds = [
        "mount -u -w /",
        "mount -t tmpfs -o size=512M tmpfs /tmp",
        "mkdir -p /bench && mount -t ufs -o ro /dev/vtbd1p1 /bench",
        f"sh /bench/security/run_suite.sh {mode}",
    ]
    while time.time() - t0 < timeout_s:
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
        out.append(c.decode("utf-8", errors="replace"))
        if stage == 0 and b"Enter full pathname" in buf:
            os.write(fd, b"\n")
            stage = 1
            buf = b""
        elif stage >= 1 and (b"root@:~ # " in buf[-32:] or b"\n# " in buf[-16:]):
            if idx < len(cmds):
                os.write(fd, (cmds[idx] + "\n").encode())
                idx += 1
                buf = b""
            else:
                break
        if b"\n" + marker in buf or b"\r\n" + marker in buf:
            break
    try:
        os.kill(pid, 9)
    except OSError:
        pass
    text = "".join(out).replace("\r", "")
    os.makedirs(f"{ROOT}/build/tests/security", exist_ok=True)
    open(f"{ROOT}/build/tests/security/{mode}.log", "w").write(text)
    return mode, time.time() - t0, text

def main():
    modes = ["juliet_good_crypdom", "juliet_bad_raw", "juliet_bad_crypdom_and_sec"]
    with ThreadPoolExecutor(max_workers=3) as ex:
        for mode, dt, text in ex.map(run_qemu, modes):
            print(f"\n================ {mode} ({dt:.1f}s) ================", flush=True)
            for line in text.splitlines():
                s = line.strip()
                if any(k in s for k in ("JULIET_", "GOOD_FAIL", "RAW_BAD_MISS", "CD_BAD_BYPASS", "SEC_TEST", "BENIGN", "SEC_SUMMARY", "=== SEC_VERIFY", "=== DONE_")) and not s.startswith("root@:~ #"):
                    print(s, flush=True)

if __name__ == "__main__":
    main()
