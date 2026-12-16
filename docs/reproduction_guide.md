# CrypDom Full-Stack Reproduction & Experiment Playbook (Agent-Ready Manual)

> **Purpose**: End-to-end operational guide enabling any developer or autonomous agent to reproduce the complete CrypDom toolchain, OS, simulators, security evaluation (RIPE + NIST Juliet), main O3CPU performance evaluation (`0c..3c`, symmetric `dec == enc`), resource overheads (LoC / `.text` / Peak RSS), and the `FID = 3..12` design-space sweep (including DWARF struct-field CDF).
> **Reference Reports**:
> - Main evaluation summary: `docs/evaluation_results.md`
> - Unified `0c..3c` (`dec == enc`) & `FID = 3..12` sweep report: `docs/fid_width_sweep_report.md`
> - Architecture & implementation deep dives: `docs/compiler_crypdom_deep_dive.md`, `docs/gem5_o3_crypdom_deep_dive.md`, `docs/crypdom-isa-spec.md`

---

## 1. Repository Topology & Branch Convention

| Repository | Mainline Branch (`crypdom`) | Experiment Branch (`exp/fid-width`) | Notes |
|---|---|---|---|
| **Root SDK** (`SigRISCV/riscv-spike-sdk`) | Default `FID=3` build system, docs, tests | Passes `CRYPDOM_FID_BITS ?= 3` in `mk/toolchain.mk` & `benchmark/app/build_apps.py` | Checkout `crypdom` for standard reproduction; `exp/fid-width` for `FID=3..12` sweep |
| `repo/llvm-project` | Full CrypDom Clang/LLVM/LLD + `FoldedVReg` spill fix | Adds `-mllvm -crypdom-fid-bits=<3..12>` & `FID>=8` hardening | Default `B=3` matches mainline |
| `repo/gem5` | Full CrypDom Minor/O3 + symmetric `crypdomEncLatency` in `LSQUnit` | Same commit as `crypdom` | Both branches include symmetric `dec == enc` |
| `repo/qemu`, `repo/opensbi`, `repo/freebsd`, `repo/gdb` | `crypdom` | *(unchanged, track `crypdom`)* | FreeBSD 16.0 + `rtld-elf` + QEMU `xcrypdom=true` |
| `benchmark/*` (15 submodules) | `crypdom` | *(unchanged, track `crypdom`)* | SPEC CPU2006, 6 Apps, UnixBench, RIPE, Juliet, CoreMark, LMBench, `crypdom-tests` |
| `repo/cross/{gmp,mpfr}` | `master` | *(unchanged)* | Cross-toolchain build deps |

### Initial Checkout
```bash
git clone -b crypdom --recursive git@github.com:SigRISCV/riscv-spike-sdk.git
cd riscv-spike-sdk
git submodule status   # verify all 21 submodules are clean
```

---

## 2. Phase 1 — Building Toolchain, Firmware, FreeBSD OS, and Simulators

All builds are orchestrated from the SDK root `Makefile`. Set `NPROC=$(nproc)` to maximize parallelism.

### 2.1 Build Order (Strict Dependency Chain)
```bash
# 1. LLVM / Clang / LLD (installs into toolchain/bin/{clang,ld.lld,llvm-objdump,llvm-dwarfdump,...})
make -j$(nproc) llvm

# 2. OpenSBI Firmware (build/opensbi/platform/generic/firmware/fw_jump.elf)
make -j$(nproc) fw_image

# 3. FreeBSD 16.0 World + Kernel + rtld-elf + Root Disk Image (rootfs/freebsd_sysroot.img)
make -j$(nproc) freebsd-all
make disk-image

# 4. CrypDom Runtime Library (libcrypdom.a + fidoff/libcrypdom.a -> rootfs/freebsd_sysroot/usr/lib/)
make libcrypdom

# 5. Simulators: QEMU (functional verification & security) and gem5 O3 (cycle-accurate performance)
make -j$(nproc) qemu
make -j$(nproc) gem5
# Ensure toolchain/bin/gem5.opt matches the newly built binary:
cp -f build/gem5/build/RISCV/gem5.opt toolchain/bin/gem5.opt
```

### 2.2 Smoke Verification Gates (Fast, Recommended Before Full Runs)
```bash
bash tests/baremetal/run_baremetal.sh   # Bare-metal ISA + QARMAv2 tests on QEMU
bash tests/llvm/run_m6_gate.sh          # MC / Intrinsics / LLD .crypdom_meta gate
bash tests/llvm/run_m7_gate.sh          # Clang Sema + IR Early/Late Lowering gate
bash tests/llvm/run_m8_gate.sh          # End-to-end multi-TU CrypDom execution gate
bash tests/gem5/run_m9_gate.sh          # gem5 Minor/O3 basic CrypDom gate
bash tests/gem5/run_m10_gate.sh         # gem5 O3 squash & speculative fault stress gate
```

---

## 3. Phase 2 — Compiling Benchmarks & Packaging `bench.img`

### 3.1 Uniform Compilation Flags (Paper Configuration)
- **Baseline (`raw`)**: `-O2 -g -falign-functions=32 -falign-loops=32 -mno-relax -march=rv64imafdc_zifencei_zicsr -mabi=lp64d`
- **CrypDom (`crypdom`)**: `-O2 -g -falign-functions=32 -falign-loops=32 -mno-relax -march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mabi=lp64d -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`
- *(Note: UnixBench uses `-O2` uniformly via `tests/gem5/run_unixbench_gem5.sh` without `-falign-*=32`.)*

### 3.2 Build SPEC CPU2006 (10 Benchmarks) & 6 Real-World C Apps
```bash
# SPEC CPU2006: perlbench, bzip2, gcc, mcf, milc, hmmer, sjeng, libquantum, h264ref, lbm
make MODE=raw spec2006
make MODE=crypdom spec2006
# Output staged at: rootfs/bench/spec2006/<bench>/{raw_<short>,crypdom_<short>}

# 6 Real-World C Apps: sqlite, zstd, lua, git, nginx, libxml2
python3 benchmark/app/build_apps.py --mode all
# Output staged at: rootfs/bench/app/<app>/{raw,crypdom}/
```

### 3.3 Packaging GPT-Wrapped `rootfs/bench.img` (CRITICAL RULES)
```bash
make bench-image
```
> [!CAUTION]
> **Two Critical `bench.img` Pitfalls (Always Check Before Running gem5!)**:
> 1. **GPT Partition Wrapper Required**: FreeBSD inside gem5 mounts `/dev/vtbd1p1`. If you ever pack a custom UFS image with `makefs -t ffs -o version=2`, you **MUST** wrap it with `mkimg -s gpt -p freebsd-ufs:=<ufs.img> -o <gpt.img>`, otherwise `mount /dev/vtbd1p1` fails!
> 2. **1.8 GiB `vtbd1` GEOM Limit**: The saved 2 GiB post-boot checkpoint (`cpt.486951900000`) caches the `vtbd1` disk geometry size (`~1.8 GiB`). Any replacement `bench.img` passed to `--bench-image` **MUST be `< 1.8 GiB`** (use symlinks and `makefs -b 128m` for multi-variant images), otherwise FreeBSD aborts reads with `g_vfs_done error = 5`!

### 3.4 Mandatory Fast Functional Verification in QEMU
Always verify zero CrypDom faults in QEMU before launching multi-hour gem5 O3 simulations:
```bash
bash tests/spec2006/run_spec2006_qemu.sh
python3 tests/apps/verify_apps_qemu.py
```
To trace any unexpected runtime CrypDom fault in QEMU, pass `-cpu rv64,xcrypdom=true,crypdom-trace-faults=true`.

---

## 4. Phase 3 — Creating the 2 GiB gem5 Post-Boot Checkpoint

All gem5 O3 benchmark scripts restore from a single FreeBSD post-boot checkpoint under `build/gem5_ckpt/freebsd_postboot_2g/cpt.*` to skip ~20 minutes of OS boot per job:
```bash
# Automatically creates checkpoint if missing, or run directly:
bash tests/gem5/run_spec2006_gem5.sh --bench 470.lbm --cpu o3
# Verify checkpoint exists:
ls -d build/gem5_ckpt/freebsd_postboot_2g/cpt.*
```

---

## 5. Phase 4 — Security Evaluation (RIPE + NIST Juliet, C0–C4 Ablation)

Runs in QEMU (`-cpu rv64,xcrypdom=true`) across all 5 ablation configurations:
- **`C0` (`raw`)**: Unprotected baseline
- **`C1` (`all-64bit + fid=off`)**: OID isolation only (no selectivity, no FID)
- **`C2` (`rand-only + fid=off`)**: OID + Selectivity (no FID)
- **`C3` (`all-64bit + fid=role`)**: OID + FID (no selectivity)
- **`C4` (`rand-only + fid=role`)**: Full CrypDom (OID + Selectivity + FID)

### Build & Execute
```bash
# Build Juliet (CWE-415, CWE-416, CWE-562, CWE-843) + RIPE (Inter-object + 3 Intra-object variants)
python3 tests/security/build_juliet.py
make MODE=crypdom ripebench
make bench-image

# Run full security evaluation matrix in QEMU (good cases 100% pass + attack mitigation)
python3 tests/security/run_juliet_and_sec_qemu.py
```
- **Counting static `lf/sf` instructions per security config**:
  ```bash
  toolchain/bin/llvm-objdump -d <binary> | grep -E '\b(lf|sf)\.(c|d)\b' | wc -l
  ```
- Expected results (detailed in `docs/evaluation_results.md`): `100%` good-case pass across all configs; `C4` blocks `100%` of inter-object RIPE (470/470), intra-object RIPE variants, and Juliet CWE-415/416/562/843 attacks while minimizing `lf/sf` instrumentation count compared to `C3`.

---

## 6. Phase 5 — Main O3CPU Performance Evaluation (`0c / 1c / 2c / 3c`, Symmetric `dec == enc`)

### 6.1 Running the 3 Benchmark Suites
```bash
# 1. UnixBench (7-window median on O3, 0c..3c)
bash tests/gem5/run_unixbench_gem5.sh --cpu o3 --windows 7 --maxjobs 48

# 2. SPEC CPU2006 (all 10 benchmarks on O3, 0c..3c)
bash tests/gem5/run_spec2006_gem5.sh --cpu o3

# 3. 6 Real-World C Apps (sqlite, zstd, lua, git, nginx, libxml2 on O3, 0c..3c)
bash tests/gem5/run_apps_gem5.sh --cpu o3
```

### 6.2 gem5 Invocation Template (Exact Symmetric `dec == enc` Flags)
```bash
toolchain/bin/gem5.opt -d <outdir> repo/gem5/configs/crypdom/freebsd.py \
  --cpu-type o3 --mem-size 2GiB \
  --disk-image rootfs/freebsd_sysroot.img \
  --bench-image <bench_img> \
  --restore-checkpoint build/gem5_ckpt/freebsd_postboot_2g/cpt.486951900000 \
  --readfile <rcS_script> \
  --crypdom --crypdom-rounds 9 --crypdom-dec-latency <L> --crypdom-enc-latency <L>
# Omit --crypdom* flags for baseline `raw`. Set L ∈ {0, 1, 2, 3}.
```

### 6.3 Mandatory Measurement Protocol (Eliminating Simulation Confounders!)
When writing or customizing rcS benchmark scripts, agents **MUST** enforce all 4 rules below:
1. **SPEC Pre-Warming & `argv[0]` Length Parity**:
   - Copy the binary to an identical path `/tmp/spec_work/<bench>/run_bin` for both `raw` and `crypdom` (equalizing `argv[0]` length and stack layout).
   - Pre-read the input file (`cat <input> >/dev/null`) **before** `/sbin/m5 resetstats` so `raw` and `crypdom` have identical `0` disk PIO during measurement.
   - *Warning for `400.perlbench`*: Only pre-read `checkspam.pl`, **NOT** the entire 53 MB `data/all/input/lib/` directory (pre-reading 53 MB in O3 stalls simulation for >30 min).
2. **App Filesystem & `$PWD` Parity**:
   - Stage `raw` and `crypdom` on the **same filesystem** (both UFS `/bench/...` or both `tmpfs`) with **equal-length directory names** (e.g., `/bench/fid_app/raw00/<app>` vs `/bench/fid_app/fid03/<app>`), and run a short warmup pass before `/sbin/m5 resetstats`.
3. **`nginx` Steady-State Warmup (Eliminate `sleep(1)` Jitter!)**:
   - Do **NOT** launch `./nginx &` inside the `resetstats..dumpstats` window! `http-client.c` calls `sleep(1)` (`~994M` `quiesceCycles` = 75% of wall time!) if `nginx` has not yet bound port 8080, causing random 1-second FreeBSD timer-tick wakeups.
   - Instead, before `/sbin/m5 resetstats`: start `./nginx ... &`, spin until `[ -s "$work/nginx.pid" ]`, and run `./http-client 20 > /dev/null 2>&1`. Then bracket ONLY `./http-client 800` with `/sbin/m5 resetstats` and `/sbin/m5 dumpstats`.
4. **Remote Launch Hygiene**:
   - For long-running gem5 batches over SSH, always detach with `nohup python3 run.py > driver.log 2>&1 < /dev/null &` so SSH idle timeouts never hang or kill child simulations.

### 6.4 Parsing `stats.txt` & Computing GeoMean
Each `stats.txt` has 2 statistics blocks (Block 1 = `m5 resetstats` → `m5 dumpstats`; Block 2 = post-dump cleanup to `m5 exit`). **Always parse Block 1**:
```python
import re, pathlib

def parse_block1(stats_path):
    txt = pathlib.Path(stats_path).read_text()
    blk1 = txt.split("---------- Begin Simulation Statistics ----------")[1]
    def g(key):
        m = re.search(rf"^{re.escape(key)}\s+([0-9.]+)", blk1, re.M)
        return float(m.group(1)) if m else 0.0
    return {
        "cycles":     g("board.processor.cores.core.numCycles"),
        "insts":      g("simInsts"),
        "quiesce":    g("board.processor.cores.core.quiesceCycles"),
        "enc_stalls": g("board.processor.cores.core.lsq0.crypdomEncStalls"),
        "stlf_hits":  g("board.processor.cores.core.lsq0.crypdomStlfHits"),
        "disk_pio":   g("board.bench_disk.pio.numPackets"),
    }

# Per-benchmark overhead (%): (cyc_cd / cyc_raw - 1.0) * 100.0
# Group GeoMean (%): (prod(1 + ov_i / 100.0) ** (1 / N) - 1.0) * 100.0
```
Expected unified `dec == enc` `0c → 3c` GeoMeans (`docs/fid_width_sweep_report.md`):
- **SPEC(10)**: `+1.67% → +2.40% → +2.88% → +3.50%`
- **APPS(6)**: `+3.23% → +3.93% → +4.44% → +4.93%`
- **ALL(16)**: `+2.25% → +2.97% → +3.46% → +4.03%`

---

## 7. Phase 6 — Porting LoC, Code Size (`.text`), and Peak RSS

1. **Porting Effort (LoC)**:
   - Compare each benchmark submodule's `crypdom` branch against its upstream/baseline commit (`git diff --shortstat <base>..crypdom`) and count total C/H lines via `cloc` or `wc -l`.
2. **App-Only `.text` Overhead (Excluding `libcrypdom.a`)**:
   - Read `.text` size of `raw` and `crypdom` binaries via `toolchain/bin/llvm-readelf -S <bin>`.
   - Subtract the summed `.text` size of `libcrypdom.a` symbols linked into the `crypdom` binary (obtain `libcrypdom.a` defined text symbols via `toolchain/bin/llvm-nm -g --defined-only rootfs/freebsd_sysroot/usr/lib/libcrypdom.a`, then sum their sizes in the linked binary via `llvm-nm --print-size <crypdom_bin>`).
   - Weighted group overhead `= (sum(cd_app_text) / sum(raw_text) - 1) * 100%`.
3. **Peak RSS (in 4 KiB Pages)**:
   - Run each benchmark under `/usr/bin/time -l` in FreeBSD (QEMU or gem5), extract `maximum resident set size` (reported in KiB by FreeBSD `time -l`), and divide by `4` to get 4 KiB pages.

---

## 8. Phase 7 — Reproducing the `FID = 3..12` Design-Space Sweep & DWARF Struct-Field CDF

### 8.1 Switch to `exp/fid-width` and Rebuild Clang
```bash
git checkout exp/fid-width
git -C repo/llvm-project checkout exp/fid-width
git -C repo/gem5 checkout exp/fid-width
make -j$(nproc) llvm   # builds toolchain/bin/clang with -mllvm -crypdom-fid-bits=<3..12>
```

### 8.2 Compile All 16 Benchmarks Across `FID = 3..12`
```bash
for B in 3 4 5 6 7 8 9 10 11 12; do
  make MODE=crypdom CRYPDOM_FID_BITS=$B spec2006
  CRYPDOM_FID_BITS=$B python3 benchmark/app/build_apps.py --mode crypdom
  mkdir -p rootfs/bench/fid_sweep/fid${B}
  # Copy built SPEC & App binaries into rootfs/bench/fid_sweep/fid${B}/<bench>
done
```
- **Verify `FID = 8..12` binaries in QEMU** (`crypdom-trace-faults=true`, must achieve `0` faults).
- **Stage compact `< 1.8 GiB` unified disk image**:
  - For Apps, create `/bench/fid_app/{raw00,fid03..fid12}/<app>` using **symlinks** to the binaries and large fixtures (e.g., `git/scan-fixture`) so the GPT-wrapped `bench_unified.img` stays `~1.5 GiB` (`< 1.8 GiB` GEOM limit).
- **Run all 224 gem5 O3 jobs**:
  - 16 benchmarks × (`raw` + `fid3` at `0c/1c/2c/3c` + `fid4..fid12` at `3c`), all with symmetric `dec_latency == enc_latency` and pre-warming (plus steady-state warmup for `nginx`).

### 8.3 Compute Static Offset Coverage CDF (`FID = 3..12`)
Disassemble each `FID = 3` binary with `toolchain/bin/llvm-objdump -d`, extract every `lf.c / lf.d / sf.c / sf.d` instruction's signed immediate offset `off`, and for each `B ∈ 3..12` count the fraction satisfying:
- `B < 12`: `-(1 << (14 - B)) <= off <= (1 << (14 - B)) - 8`
- `B == 12`: `off == 0`
Expected `ALL(16)` CDF (346,800 `lf/sf` instructions): `100.00% → 97.46% → 94.84% → 90.12% → 81.62% → 70.98% → 57.83% → 42.86% → 29.90% → 29.66%`.

### 8.4 Compute Pure-Application Struct Field Satisfaction CDF (DWARF)
All 16 raw binaries are compiled with `-g` and contain full `.debug_info`:
1. Run `toolchain/bin/llvm-dwarfdump --debug-info <raw_bin>` on all 16 binaries.
2. Parse every non-declaration `DW_TAG_structure_type` with `DW_AT_byte_size > 0` and at least 1 `DW_TAG_member`.
3. Exclude system header structs (`DW_AT_decl_file` containing `/usr/include/`, `/freebsd`, `/toolchain/`).
4. Deduplicate per binary by `(struct_name, byte_size, num_fields, num_ptr_fields)` (resolving pointer fields through `DW_TAG_typedef / const / volatile / restrict` chains to `DW_TAG_pointer_type`).
5. For each `B ∈ 3..12`, compute the fraction of structs with `num_fields <= 2^B` and `num_ptr_fields <= 2^B`.
Expected totals: **2,295** pure application structs (**1,750** pointer-bearing):
- `FID = 3`: `78.69%` all structs / `92.63%` pointer structs
- `FID = 6`: `99.52%` all structs / `99.94%` pointer structs (`100.00%` on SPEC CPU2006)
- `FID = 9..12`: `100.00%` / `100.00%`

---

## 9. Quick Troubleshooting Reference for Agents

| Symptom | Root Cause | Fix |
|---|---|---|
| `mount: /dev/vtbd1p1: No such file or directory` | Raw UFS image passed to `--bench-image` without GPT wrapper | Wrap with `mkimg -s gpt -p freebsd-ufs:=<ufs> -o <gpt>` |
| `g_vfs_done():vtbd1p1 ... error = 5` | Replacement `bench.img` exceeds `~1.8 GiB` GEOM size cached in checkpoint | Shrink image `< 1.8 GiB` using symlinks + `makefs -b 128m`, or regenerate checkpoint |
| `nginx` `0c..3c` fluctuates wildly & `quiesceCycles ≈ 994M` | `http-client` hit `sleep(1)` waiting for `nginx` inside `resetstats` window | Boot `nginx`, wait for `nginx.pid`, run `./http-client 20` *before* `m5 resetstats` |
| `FID = 10` (or one directory) runs faster with `-48` disk PIO | Cold UFS inode/readahead difference across directory entries | Pre-warm binary to `/tmp/spec_work/<bench>/run_bin` & `cat` input before `resetstats` |
| `400.perlbench` pre-warm hangs >30 min | `find data/all/input -exec cat` reads 53 MB in O3CPU | Only `cat checkspam.pl >/dev/null` |
| Long SSH batch hangs after gem5 exits | Child processes inherited SSH stdout/stderr FDs | Launch via `nohup python3 run.py > driver.log 2>&1 < /dev/null &` |
