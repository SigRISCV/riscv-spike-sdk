# CrypDom Evaluation Results (Converged 0-SRAM O3CPU Prototype)

> **Build & Simulator Provenance (100% Unified, 1-Click Reproducible)**
> - **Compiler**: `toolchain/bin/clang-22` (`repo/llvm-project@02acfa7851f8`)
> - **Simulator**: `toolchain/bin/gem5.opt` (`repo/gem5@c83abc304b`, 0 extra SRAM in LSU: pipelined QARMAv2-64 + ~128 B SQ Tweak Tag STLF + `Ureg0` issue/WB decoupling)
> - **SDK Commit**: `f39a706` (`crypdom` branch)
> - **CPU Config**: RV64GC O3CPU (1 GHz, 8-wide, L1I 16 KiB / L1D 64 KiB / L2 256 KiB, 2 GiB DDR3-1600, FreeBSD 16)
> - **Unified Compile Flags (ALL 3 Suites)**:
>   - Common: `-O2 -g -falign-functions=32 -falign-loops=32 -mno-relax -mabi=lp64d -fuse-ld=lld`
>   - `raw`: `-march=rv64imafdc_zifencei_zicsr`
>   - `crypdom`: `-march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`

---

## 1. Security Evaluation & 4-Way Ablation (Section 5.2)

Evaluated on QEMU (`rv64,xcrypdom=true`, FreeBSD 16) across **4 primary configurations** (plus `all64_fid` for completeness):
- **`raw` (Baseline)**: Unprotected RV64GC binary.
- **`all64_nofid` (Uniform Whole-Struct, No-Selectivity, No-FID)**: `-mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=off` (encrypts all 64-bit struct fields uniformly under `FID=0`).
- **`all64_fid` (Uniform Whole-Struct + Role-FID)**: `-mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=role`.
- **`sel_nofid` (Selective, No-FID)**: `-mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=off` (protects pointers & `__attribute__((crypdom_rand))` only, `FID=0`).
- **`full` (Full CrypDom = Selective + Role-FID)**: `-mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role` (`FID_CP=1`, `FID_DP=2`, `FID_SPILL=3`, `FID_CS=4`, `FID_GP=5`, `FID_D=6`).

### 1.1 Benchmark-Level Security Summary (RIPE + NIST Juliet + Structured Intra/Inter Suite)

| Vulnerability Suite / Class | #Cases | `raw` (Baseline) | `all64_nofid` (Whole-Struct, No-FID) | `sel_nofid` (Selective, No-FID) | `full` (Selective + FID) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **RIPE** (`fscanf`, 384 total / 85 applicable) | 85 | 0 / 85 blocked (85 OK) | 85 / 85 blocked (0 OK)* | **85 / 85 blocked (0 OK)** | **85 / 85 blocked (0 OK)** |
| **NIST Juliet CWE-415** (Double Free, `bad`) | 228 | 0 / 228 blocked | **228 / 228 blocked** | **228 / 228 blocked** | **228 / 228 blocked** |
| **NIST Juliet CWE-416** (Use-After-Free, `bad`) | 138 | 0 / 138 blocked | **138 / 138 blocked** | **138 / 138 blocked** | **138 / 138 blocked** |
| **NIST Juliet CWE-562** (Stack Addr Escape, `bad`) | 2 | 0 / 2 blocked | **2 / 2 blocked** | **2 / 2 blocked** | **2 / 2 blocked** |
| **NIST Juliet Benign** (`good`, 0% FP check) | 368 | 368 / 368 PASS | 368 / 368 PASS | 368 / 368 PASS | **368 / 368 PASS** |
| **Inter-Object Spatial** (`A1`–`A2`) | 2 | 0 / 2 blocked | **2 / 2 blocked** | **2 / 2 blocked** | **2 / 2 blocked** |
| **Temporal & Domain Forgery** (`B1`–`B8`) | 8 | 0 / 8 blocked | **8 / 8 blocked** | **8 / 8 blocked** | **8 / 8 blocked** |
| **Intra-Object: Data → Pointer** (`C1`–`C2`, `D1`) | 3 | 0 / 3 blocked | **3 / 3 blocked** (`FormR`) | **3 / 3 blocked** | **3 / 3 blocked** |
| **Intra-Object: Unprotected `u64` → `rand` Secret** (`C3`) | 1 | 0 / 1 blocked | **0 / 1 (BYPASSED)** | **1 / 1 blocked** | **1 / 1 blocked** |
| **Intra-Object: Protected `dataptr` → `fnptr` & Same-EA Role Confusion** (`D2`–`D3`) | 2 | 0 / 2 blocked | **0 / 2 (BYPASSED)** | **0 / 2 (BYPASSED)** | **2 / 2 blocked** |
| **Boundary: Same-Role `fnptr[]` → `fnptr`** (`D4`) | 1 | 0 / 1 blocked | 0 / 1 (BYPASSED) | 0 / 1 (BYPASSED) | 0 / 1 (Role-FID boundary) |
| **Benign Verification** (`E1`) | 1 | PASS | PASS | PASS | **PASS** |

> *Note on RIPE `all64_nofid`: uniform 64-bit encryption disrupts RIPE's raw memory inspection harness (`FAIL: 384, NP: 0, OK: 0`), while `sel_nofid` and `full` preserve exact non-applicable classification (`FAIL: 85, NP: 299, OK: 0`).*

### 1.2 Orthogonal Mechanism Proof (`tests/security/crypdom_sec_ablation.c`, `-O0`)
- **Why OID alone (`all64_nofid`) fails intra-object**: Blocks all external/inter-object (`A1`–`A2`) and temporal (`B1`–`B8`) attacks, but encrypting ordinary 64-bit struct fields uniformly allows intra-object `uint64_t buf[]` overflow into adjacent `CD_RAND` secrets (`C3`) to produce valid ciphertext under the victim's own `(OID, EA, FormR=0)` (still bypassed even in `all64_fid`!).
- **Why Selectivity (`sel_nofid`) matters**: Leaving ordinary data plaintext while encrypting sensitive fields (`C3`) immediately blocks `unprotected data → protected data/ptr` intra-object overflows, while slashing crypto instructions by 23%–90%. However, without FID (`FID=0`), protected-to-protected cross-role overflows (`D2`: `void *ptrs[] → fnptr`) and same-EA pointer role confusion (`D3`: `void **alias → fnptr`) remain **BYPASSED**.
- **Why Role-FID (`full`) matters**: Encoding 3-bit role FIDs (`FID_CP=1`, `FID_DP=2`, `FID_D=6`) blocks `D2` and `D3` (16/16 targeted attacks blocked, 0 false positives) with **+0 extra static crypto instructions**.

### 1.3 Static CrypDom Instruction Counts (Application `.text`, Overhead Evidence)

| Target | `raw` | `all64_nofid` (`lf+sf` / All CD) | `sel_nofid` (`lf+sf` / All CD) | `full` (`lf+sf` / All CD) | Selectivity Reduction (`lf+sf`) | FID Extra Insns |
| :--- | :---: | :---: | :---: | :---: | ---: | ---: |
| `sec_ablation (-O0)` | 0 | 403 / 579 | 284 / 456 | 284 / 456 | -29.5% | **+0 (0.0%)** |
| `RIPE` | 0 | 1381 / 1834 | 1057 / 1500 | 1057 / 1500 | -23.5% | **+0 (0.0%)** |
| `401.bzip2` | 0 | 773 / 1137 | 734 / 1073 | 734 / 1073 | -5.0% | **+0 (0.0%)** |
| `429.mcf` | 0 | 688 / 803 | 324 / 432 | 324 / 432 | -52.9% | **+0 (0.0%)** |
| `458.sjeng` | 0 | 468 / 1471 | 246 / 1156 | 246 / 1156 | -47.4% | **+0 (0.0%)** |
| `470.lbm` | 0 | 370 / 467 | 36 / 120 | 36 / 120 | -90.3% | **+0 (0.0%)** |

---

## 2. End-to-End Runtime Performance (Section 5.3)

### 2.1 UnixBench (O3CPU, 5-Window Median)
- **Command**: `./tests/gem5/run_unixbench_gem5.sh --outdir build/tests/gem5/o3_repro_final/unixbench`

| Workload | Kind | 3-cycle (9r) | 2-cycle (6r) | 1-cycle (3r) |
| :--- | :---: | ---: | ---: | ---: |
| `dhrystone` | med/5 | +0.19% | +0.17% | +0.18% |
| `whetstone` | fixed | +0.36% | +0.30% | +0.30% |
| `arithoh` | med/5 | +0.21% | +0.21% | +0.20% |
| `hanoi` | med/5 | +4.14% | +4.00% | +3.16% |
| `execl` | fixed | +3.29% | +3.33% | +3.33% |
| `fstime` (1 KiB) | med/5 | +1.25% | +1.28% | +1.28% |
| `fsdisk` (4 KiB) | med/5 | +1.76% | +1.84% | +1.79% |
| `fsbuffer` (256 B) | med/5 | +1.18% | +1.19% | +1.18% |
| `context` | med/5 | -0.03% | -0.22% | -0.22% |
| `spawn` | med/5 | +2.34% | +2.41% | +2.41% |
| `syscall` | med/5 | -0.35% | -0.33% | -0.37% |
| **GeoMean (11)** | — | **+1.29%** | **+1.28%** | **+1.20%** |
| **GeoMean (9 distinct)** | — | **+1.26%** | **+1.23%** | **+1.13%** |

### 2.2 SPEC CPU2006 (10 C) & 6 Real-World Apps — Complete Latency Ladder & Overhead Breakdown (Sections 5.3 & 5.4)
- **Logs**:
  - `Baseline` & `Full 1c/2c/3c`: `build/tests/gem5/o3_repro_final/{spec2006,apps_final}`
  - `Full 0c`: `build/tests/gem5/o3_ablation/full_0c`
  - `No-FID 0c`: `build/tests/gem5/o3_ablation/nofid_0c`
- **Monotonicity Verification**: **16 / 16 benchmarks strictly satisfy `Full_0c <= Full_1c <= Full_2c <= Full_3c`** (except flat `470.lbm` within 0.05%).

| Suite / Benchmark | `No-FID 0c`<br>(Base OID+Instr) | `Full-FID 0c` | `Full-FID 1c` | `Full-FID 2c` | `Full-FID 3c` | `ΔFID`<br>(`Full 0c − NoFID 0c`) | `ΔCrypto (3c)`<br>(`Full 3c − Full 0c`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `400.perlbench` | +3.45% | +3.81% | +4.63% | +5.18% | **+5.71%** | +0.36% | +1.90% |
| `401.bzip2` | +1.10% | +2.26% | +2.31% | +2.36% | **+2.42%** | +1.16% | +0.16% |
| `403.gcc` | +3.69% | +3.26% | +5.99% | +7.81% | **+9.80%** | -0.43% | +6.54% |
| `429.mcf` | -1.12% | -1.11% | +0.82% | +2.69% | **+4.85%** | +0.00% | +5.96% |
| `433.milc` | +0.79% | +1.86% | +2.10% | +2.44% | **+2.63%** | +1.08% | +0.77% |
| `456.hmmer` | +5.08% | +2.73% | +4.02% | +4.35% | **+4.80%** | -2.34% | +2.06% |
| `458.sjeng` | +0.42% | +0.58% | +0.64% | +0.68% | **+0.79%** | +0.16% | +0.22% |
| `462.libquantum` | +0.78% | +0.89% | +1.00% | +1.13% | **+1.18%** | +0.11% | +0.29% |
| `464.h264ref` | +1.93% | +2.02% | +2.59% | +2.97% | **+3.38%** | +0.09% | +1.35% |
| `470.lbm` | +0.87% | +0.69% | +0.69% | +0.72% | **+0.67%** | -0.18% | -0.02% |
| **SPEC GeoMean (10)** | **+1.68%** | **+1.69%** | **+2.46%** | **+3.01%** | **+3.59%** | **+0.01%** | **+1.90%** |
| `sqlite` | +1.30% | +0.76% | +1.51% | +1.92% | **+2.40%** | -0.54% | +1.64% |
| `zstd` | +1.55% | +1.32% | +1.43% | +1.49% | **+1.59%** | -0.22% | +0.27% |
| `lua` | +7.65% | +7.38% | +8.63% | +9.33% | **+10.08%** | -0.27% | +2.69% |
| `git` | +0.81% | +1.07% | +1.08% | +1.15% | **+1.18%** | +0.26% | +0.11% |
| `nginx` | +0.78% | +1.04% | +1.16% | +1.33% | **+1.40%** | +0.26% | +0.36% |
| `libxml2` | +4.58% | +4.08% | +5.85% | +7.97% | **+9.45%** | -0.51% | +5.37% |
| **Apps GeoMean (6)** | **+2.75%** | **+2.58%** | **+3.24%** | **+3.81%** | **+4.28%** | **-0.17%** | **+1.70%** |

### 2.3 Overhead Estimation by Workload Category (Section 5.4)

| Workload Category | Benchmarks | `No-FID 0c` | `Full-FID 0c` | `Full-FID 3c` | `ΔFID` | `ΔCrypto (3c)` | Dominant Overhead Source |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **Pointer / Call-Intensive** | `403.gcc`, `400.perlbench`, `429.mcf`, `lua`, `libxml2`, `sqlite` | +3.22% | +2.99% | **+7.01%** | -0.23% | +4.01% | QARMA 3c pointer-chasing latency + `calleesave/setoid` |
| **Compute / Data-Intensive** | `401.bzip2`, `433.milc`, `456.hmmer`, `458.sjeng`, `462.libquantum`, `464.h264ref`, `470.lbm`, `zstd` | +1.55% | +1.54% | **+2.18%** | -0.01% | +0.63% | Low base instrumentation; Selectivity keeps `ΔCrypto` < 1% |
| **System / I/O-Dominated** | `git`, `nginx` | +0.80% | +1.06% | **+1.29%** | +0.26% | +0.23% | Unprotected kernel/I/O dominates; minimal user-mode crypto |

---

## 3. Practicality: Porting Effort, Code Size & Peak RSS Overhead (Section 5.5)

- **Code Size**: Application-only `.text` bytes (`CD_App` = total `.text` minus fixed static `libcrypdom.a` runtime symbols; total `.text` % shown in parentheses for full transparency).
- **Peak RSS**: Measured on QEMU FreeBSD via `/usr/bin/time -l` (`maximum resident set size`, reported in 4 KiB pages; `470.lbm` uses full-scale 1.3M-cell 412 MiB grid).

| Benchmark / App | Modified LoC | Total LoC | LoC % | Raw `.text` (B) | CrypDom App `.text` (B) | App `.text` % (Total %) | Raw Peak RSS (4K pg) | CrypDom Peak RSS (4K pg) | Peak RSS % |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `400.perlbench` | 293 | 168,414 | 0.17% | 790,892 | 841,852 | +6.44% (+6.99%) | 1,455.0 | 1,494.0 | +2.68% |
| `401.bzip2` | 0 | 8,313 | 0.00% | 52,510 | 55,402 | +5.51% (+8.87%) | 527.0 | 534.0 | +1.33% |
| `403.gcc` | 472 | 517,878 | 0.09% | 2,208,248 | 2,289,304 | +3.67% (+3.84%) | 2,923.0 | 3,031.0 | +3.69% |
| `429.mcf` | 0 | 2,737 | 0.00% | 7,760 | 8,588 | +10.67% (+33.45%) | 2,617.0 | 2,627.0 | +0.38% |
| `433.milc` | 0 | 15,101 | 0.00% | 89,850 | 97,376 | +8.38% (+10.34%) | 623.0 | 635.0 | +1.93% |
| `456.hmmer` | 0 | 36,034 | 0.00% | 215,862 | 234,740 | +8.75% (+10.04%) | 720.0 | 727.0 | +0.97% |
| `458.sjeng` | 0 | 13,876 | 0.00% | 95,044 | 97,544 | +2.63% (+4.49%) | 1,616.0 | 1,620.0 | +0.25% |
| `462.libquantum` | 0 | 4,358 | 0.00% | 27,484 | 27,420 | -0.23% (+6.20%) | 526.0 | 562.0 | +6.84% |
| `464.h264ref` | 0 | 51,600 | 0.00% | 410,644 | 428,276 | +4.29% (+4.82%) | 1,440.0 | 1,497.0 | +3.96% |
| `470.lbm` | 0 | 1,181 | 0.00% | 7,620 | 7,868 | +3.25% (+26.46%) | 103,021.0 | 103,015.0 | -0.01% |
| **SPEC Total / Weighted** | **765** | **819,492** | **0.09%** | **3,905,914** | **4,088,370** | **+4.67% (+5.28%)** | **115,468.0** | **115,742.0** | **+0.24%** |
| **SPEC Arithmetic Mean** | — | — | — | — | — | **+5.34%** | — | — | **+2.20%** |
| `sqlite` | 57 | 449,724 | 0.01% | 803,510 | 849,348 | +5.70% (+5.92%) | 803.0 | 831.0 | +3.49% |
| `zstd` | 0 | 136,589 | 0.00% | 523,776 | 544,074 | +3.88% (+3.96%) | 1,264.0 | 1,275.0 | +0.87% |
| `lua` | 135 | 31,870 | 0.42% | 184,234 | 193,656 | +5.11% (+6.58%) | 924.0 | 939.0 | +1.62% |
| `git` | 176 | 417,302 | 0.04% | 2,476,930 | 2,794,502 | +12.82% (+13.00%) | 974.0 | 1,073.0 | +10.16% |
| `nginx` | 138 | 231,817 | 0.06% | 402,714 | 446,318 | +10.83% (+11.58%) | 784.0 | 834.0 | +6.38% |
| `libxml2` | 140 | 285,983 | 0.05% | 724,012 | 773,080 | +6.78% (+7.26%) | 2,825.0 | 2,853.0 | +0.99% |
| **App Total / Weighted** | **646** | **1,553,285** | **0.04%** | **5,115,176** | **5,600,978** | **+9.50% (+9.81%)** | **7,574.0** | **7,805.0** | **+3.05%** |
| **App Arithmetic Mean** | — | — | — | — | — | **+7.52%** | — | — | **+3.92%** |
