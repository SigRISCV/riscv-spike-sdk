#!/usr/bin/env python3
"""Prepare identical deterministic scaled/focused fixtures for raw and crypdom apps."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
APP_DIR = ROOT / "benchmark/app"
STAGE = ROOT / "rootfs/bench/app"


def main():
    for mode in ("raw", "crypdom"):
        # 1. Lua: generate complex-workload.lua
        lua_dir = STAGE / "lua" / mode
        if lua_dir.exists():
            subprocess.run(
                [sys.executable, str(APP_DIR / "payloads/lua/generate_complex.py"),
                 "--output", str(lua_dir / "complex-workload.lua")],
                check=True,
            )
            print(f"[OK] lua/{mode}/complex-workload.lua")

        # 2. Git: generate scan-fixture (2048 x 8KiB files = 16MiB)
        git_dir = STAGE / "git" / mode
        if git_dir.exists():
            fixture = git_dir / "scan-fixture"
            if fixture.exists():
                shutil.rmtree(fixture)
            fixture.mkdir(parents=True)
            paths = []
            expected = []
            for number in range(2048):
                relative = f"group-{number // 64:02d}/record-{number:04d}.txt"
                path = fixture / relative
                path.parent.mkdir(exist_ok=True)
                seed = hashlib.sha256(str(number).encode()).hexdigest().encode() + b"\n"
                content = (seed * 127)[:8192]
                assert len(content) == 8192
                path.write_bytes(content)
                paths.append(relative)
                expected.append(hashlib.sha1(b"blob 8192\0" + content).hexdigest())
            subprocess.run(["git", "init", "-q", "--object-format=sha1", str(fixture)], check=True)
            subprocess.run(["git", "-C", str(fixture), "add", "."], check=True)
            (git_dir / "scan-paths.txt").write_text("\n".join(paths) + "\n")
            (git_dir / "scan-hashes.expected").write_text("\n".join(expected) + "\n")
            index = subprocess.check_output(["git", "-C", str(fixture), "ls-files", "--stage"])
            (git_dir / "scan-index.expected").write_bytes(index)
            shutil.copy2(APP_DIR / "payloads/git/scan-workload.sh", git_dir)
            print(f"[OK] git/{mode}/scan-fixture (2048 files)")

        # 3. jq: verify input.json & expected.json
        jq_dir = STAGE / "jq" / mode
        if jq_dir.exists() and not (jq_dir / "input.json").exists():
            records = [{"id": n, "group": n % 16, "value": n % 100, "name": f"record-{n:05d}"}
                       for n in range(10000)]
            (jq_dir / "input.json").write_text(json.dumps(records) + "\n")
            (jq_dir / "expected.json").write_text("[10000,495000]\n")
            print(f"[OK] jq/{mode}/input.json")


if __name__ == "__main__":
    main()
