# CrypDom Full-Stack Evaluation Results (Paper-Ready Reference)

> **Frozen Reproducible Baseline (`crypdom` branches)**
> - **Compiler (`repo/llvm-project@02acfa7851f8`)**: Clang/LLVM 22.0.0 (`-march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`).
> - **Cycle-Accurate Simulator (`repo/gem5@c83abc304b`)**: gem5 v25.1.0.0 **O3CPU** with 0-SRAM CrypDom LSU (QARMAv2-64 pipeline + ~128 B SQ Tweak-Tag STLF + `Ureg0` decoupling).
> - **Functional Emulator (`repo/qemu@8814112532`)**: QEMU v10.1.50 (`-cpu rv64,xcrypdom=true`; default-off ablation flag `crypdom-no-r=true` forces `tweak_r = 0` for `C1/C3` security ablation).
> - **OS & Firmware**: FreeBSD 16.0 (`repo/freebsd@0111a1d1740`) + OpenSBI v1.7 (`repo/opensbi@23d142d0`) + user-space `libcrypdom.a` (`runtime/libcrypdom/`).
> - **Unified Performance Compile Flags (All 3 Suites)**: `-O2 -g -falign-functions=32 -falign-loops=32 -mno-relax -mabi=lp64d -fuse-ld=lld`.

---

## 1. Full-Stack Implementation Development Effort (LoC)

Measured via `git diff --numstat` against each component's clean upstream base branch, plus the standalone `runtime/libcrypdom` C runtime library.

| Component | Upstream Base → Branch | Modified Files | Added (+) | Deleted (-) | Net LoC | Total Churn | Primary Breakdown |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **OpenSBI** (`repo/opensbi`) | `master..crypdom` | 6 | +99 | -0 | 99 | 99 | `.c` (+76), `.h` (+16), `.mk` (+7): M-mode `MKEY` cold-boot/SMP init & `CAUSE_CRYPDOM_FAULT` (24) delegation |
| **FreeBSD Kernel + rtld** (`repo/freebsd`) | `main..crypdom` | 22 | +1,335 | -3 | 1,332 | 1,338 | `.c` (+1,140), `.h` (+177), `.S` (+15): SMP context/signal/ptrace ShadowReg & key save/restore + `rtld-elf` relocation/record loader |
| **User Runtime** (`runtime/libcrypdom`) | New (`crypdom`) | 10 | +896 | -0 | 896 | 896 | `pthread_wrap.c` (265), `vprintf_wrap.c` (140), `setjmp_wrap.c` (133), `strto_wrap.c` (77), `crypdom_rt.c` (70), `exec_wrap.c` (59), `getopt.c` (53), `qsort.c` (48), `environ_rt.c` (26), `bsearch.c` (25) |
| **LLVM / Clang / LLD** (`repo/llvm-project`) | `main..crypdom` | 88 | +7,268 | -57 | 7,211 | 7,325 | `.cpp` (+6,279/-55), `.h` (+580/-2), `.td` (+402): Clang CrypDom codegen, IR/MIR passes, Post-RA `lf` latency scheduler, RV64 ISA/TableGen, LLD metadata |
| **QEMU** (`repo/qemu`) | `master..crypdom` | 15 | +1,291 | -8 | 1,283 | 1,299 | `.c` (+720/-3), `.h` (+269), `.inc` (+264/-5), `.decode` (+36): `xcrypdom0p1` decoder/helpers, QARMAv2-64, 26-bit ShadowRegs, CSR-free `CALLEE`, 1-cycle `SWITCHS` *(+6/-2 lines for default-off `crypdom-no-r` ablation knob)* |
| **gem5** (`repo/gem5`) | `stable..crypdom` | 51 | +3,792 | -45 | 3,747 | 3,837 | `.cc` (+2,084/-27), `.hh` (+913/-4), `.py` (+570/-2), `.isa` (+205/-7): ISA/QARMAv2-64 (`crypdom.cc` 1,363 + `qarmav2.hh` 226), O3CPU LSU/Rename/Commit (~336), MinorCPU LSQ (~197), board/boot configs (`configs/crypdom/` 514) |
| **Total Full-Stack** | — | **192** | **+14,681** | **-113** | **14,568** | **14,794** | **Software Stack (OpenSBI + FreeBSD + Runtime + LLVM)**: `+9,598 / -60`; **Simulators (QEMU + gem5)**: `+5,083 / -53` |

---

## 2. gem5 O3CPU & Memory System Configuration

Extracted directly from `repo/gem5/configs/crypdom/freebsd.py` and the exact simulated `config.ini` (`board.processor.cores.core`, `board.cache_hierarchy`, `board.memory`).

### 2.1 Core Pipeline, Out-of-Order Structures & Functional Units

| Category | Parameter | Value |
| :--- | :--- | :--- |
| **ISA & System** | Architecture / OS / Checkpoint | RV64GC (Sv39) + `xcrypdom0p1` / FreeBSD 16.0 / post-boot 2 GiB checkpoint |
| **Clock** | Core & System Clock | **1.0 GHz** (`clock = 1000` ticks/cycle @ 1 ps/tick) |
| **CPU Model** | Pipeline Model | gem5 `BaseO3CPU` (single-core, 1 hardware thread) |
| **Pipeline Widths** | Fetch / Decode / Rename / Dispatch / Issue / WB / Commit | **8-wide** across all stages (`fetchWidth = decodeWidth = renameWidth = dispatchWidth = issueWidth = wbWidth = commitWidth = 8`) |
| **Stage Latencies** | F→D / D→R / R→IEW / IEW→C / C→D / C→F | 1 / 1 / 2 / 1 / 1 / 1 cycles |
| **Front-End Buffers** | Fetch Buffer / Fetch Queue | 64 B / 32 entries |
| **OoO Buffers** | ROB / IQ / Load Queue (LQ) / Store Queue (SQ) | **192 ROB** / **64 IQ** / **32 LQ** / **32 SQ** |
| **Physical Regs** | Phys Int / FP / Vec / CC Registers | **256** / **256** / **256** / **256** |
| **Memory Disambiguation** | Store-Set Predictor (`LFSTSize` / `SSITSize` / clear period) | 1,024 / 1,024 / 250,000 cycles |
| **Branch Predictor** | Conditional Predictor | `TournamentBP`: 2,048-entry local (2,048 history, 2-bit ctr), 8,192-entry global (2-bit ctr), 8,192-entry choice (2-bit ctr) |
| **Branch Targets** | BTB / RAS / Indirect Predictor | `SimpleBTB` 4,096 entries (16-bit tag) / `ReturnAddrStack` 16 entries / `SimpleIndirectPredictor` 256 sets × 2 ways |
| **Functional Units** | `fuPool` Execution Units | 6× `IntAlu` (1c), 2× `IntMultDiv` (3c mult), 4× `FloatAdd` (2c), 2× `FloatMultDiv` (4c), 4× `RdWrPort` (1c), 4× `SimdAdd` (1c), 1× `System` (1c) |

### 2.2 Cache Hierarchy, MMU/TLB & Main Memory

| Component | Configuration |
| :--- | :--- |
| **Cache Line Size** | 64 Bytes |
| **ITLB / DTLB** | 64-entry `RiscvTLB` (instruction) / 64-entry `RiscvTLB` (data) |
| **L1 Instruction Cache** | **16 KiB**, 8-way set-associative, LRU, 1c tag / 1c data / 1c resp, 16 MSHRs (20 tgts/MSHR), 8 write buffers, `StridePrefetcher` (64-entry, 4-way) |
| **L1 Data Cache** | **64 KiB**, 8-way set-associative, LRU, 1c tag / 1c data / 1c resp, 16 MSHRs (20 tgts/MSHR), 8 write buffers, `StridePrefetcher` (64-entry, 4-way) |
| **L2 Unified Cache** | **256 KiB**, 16-way set-associative, LRU, 10c tag / 10c data / 1c resp, 20 MSHRs (12 tgts/MSHR), 8 write buffers, `StridePrefetcher` (64-entry, 4-way) |
| **Page-Table Walk Caches** | Private IPTW & DPTW caches: **8 KiB** each, 4-way, LRU, 1c tag/data, 20 MSHRs |
| **Main Memory (DRAM)** | **2 GiB** `SingleChannelDDR3_1600`: 1 channel, 2 ranks/ch, 8 devices/rank (8-bit bus, 512 MiB/dev), 8 banks/rank, burst length 8; `tCK = 1.25 ns`, `tRP = tRCD = tCL = 13.75 ns`, `tRAS = 35 ns`, `tRFC = 260 ns`, `tREFI = 7.8 us` |

### 2.3 CrypDom Microarchitectural Extensions (0-SRAM LSU Design)

| Hardware Extension | Implementation Details | Storage / Latency |
| :--- | :--- | :--- |
| **Shadow Registers (`ShadowReg`)** | Paired with 31 writable GPRs (`x1–x31`) + `PC` (26 bits each: 1-bit `V` + 25-bit Sv39 `OID`) + two 64-bit privileged key registers (`128-bit K`) | **104 B / hart** (ShadowRegs) + 16 B key |
| **QARMAv2-64 Crypto Pipeline** | Non-malleable 64-bit tweakable block cipher with 128-bit key `K` and 68-bit zero-extended tweak `(r, OID[24:0], FID[2:0], VA[38:0])` | **Store `enc`**: 0c added (overlapped with DTLB); **Load `dec`**: 9 rounds = **3c** (20 S-box layers), 6 rounds = **2c** (14 S-box layers), 3 rounds = **1c** (8 S-box layers), plus **0c** ablation |
| **Tweak-Checked STLF** | Each of the 32 SQ entries tags buffered CrypDom stores with its 29-bit `(r, OID, FID)` tweak; a matching younger CrypDom load forwards plaintext directly (0c cipher bypass), while a tweak mismatch raises `CRYPDOM_FAULT` | **~128 B** metadata in existing SQ (0 standalone SRAM) |
| **ISA / Micro-op Decoupling** | `CALLEESAVE` / `CALLEERESTORE` use CSR-free `Ureg0` register tracking (dynamic `r = V`, plaintext fast-path for `V == 0` slots + encrypted `V`-bitmap); 1-cycle `SWITCHS` freezes ShadowRegs across uninstrumented external calls | 0 SRAM caches (no Vmap / FrameCache SRAM) |

---

## 3. Security Evaluation & Mechanism Ablation (QEMU)

### 3.1 Security Benchmark Suites: Case Counts, Modifications & Targets

| Suite / Subset | Attack Cases | Benign Cases | Memory Segments / Variants | Attack Targets & Vulnerability Mechanism | Porting / Harness Notes |
| :--- | ---: | ---: | :--- | :--- | :--- |
| **Stock RIPE — Intra-Object** | **80** | 80* | `stack, heap, data, bss` × `direct, indirect` × all 10 overflow funcs (`memcpy, strcpy, strncpy, sprintf, snprintf, strcat, strncat, sscanf, fscanf, homebrew`) | `structfuncptr*`: overflows `char buffer[]` inside `struct attackme` into adjacent `func_ptr` (code pointer) | **Unmodified** upstream RIPE C source (`-O0 -fno-stack-protector -fno-pie`); all 10 functions enabled, zero exclusions |
| **Stock RIPE — Inter-Object** | **770** | 770* | 4 segments × 10 overflow funcs (`250 direct` + `520 indirect`, incl. `300 longjmp*`) | Cross-object OOB corrupting `ret` (return addr), `baseptr` (saved FP), `funcptr{stackvar,stackparam,heap,data,bss}`, and `longjmp{stackvar,stackparam,heap,data,bss}` (`createfile`, `returnintolibc`, `rop` payloads) | **Unmodified** RIPE source; all 300 `longjmp*` cases now protected via `runtime/libcrypdom/setjmp_wrap.c` (vs. 550 in prior version) |
| **Stock Juliet — CWE-415** | **228** | **228** | All CWE-415 `s01` C flow variants (`01–84`, `char/int/long/int64/struct/wchar_t`) | Double Free: first `free` → victim reallocates chunk with `struct juliet_slot { void (*cb)(void); }` (`OID_2`) → second `free` releases victim → attacker alias writes `juliet_target_cb` (`OID_3`) → victim invokes `cb()` | Unmodified Juliet testcases linked with `tests/security/juliet_harness.c` (`-O0`) that models deterministic reallocation & exploitation (`juliet_bad_malloc/free`); Good binaries unmodified (`-DOMITBAD`) |
| **Stock Juliet — CWE-416** | **138** | **138** | All CWE-416 C flow variants (`malloc_free_*` + `return_freed_ptr_*`) | Use-After-Free: `free(p)` → chunk reallocated with `juliet_slot` (`OID_2`, `juliet_target_cb`) → bad sink dereferences dangling pointer `stale` (`OID_1`) via `juliet_uaf_check()` | Same `juliet_harness.c` exploitation sink on bad binaries (`-O0`); unmodified Good binaries |
| **Stock Juliet — CWE-562** | **2** | **2** | `return_buf` / `return_local` stack address escape | Stack Address Escape: callee returns dangling stack pointer (`OID_1`) → sibling frame `juliet_cwe562_reuse_frame()` reuses stack slot (`OID_2`) → caller invokes escaped pointer | Same `juliet_harness.c` sibling-frame reuse (`-O0`); unmodified Good binaries |
| **RIPE-64 `Sel`** (`3b_Sel`) | **16** | **16** | RIPE 4-segment `struct attackme` (`stack, heap, data, bss`) × 2 targets × 2 copy loops (`loop`, `unrolled2`) | `struct { uint64_t buffer[32]; __rand uint64_t auth_token; }`: 64-bit ordinary-data OOB overwrites adjacent `__rand` sensitive field (`plain → r=0, F_D`) | Minimal typed 64-bit extension (`tests/security/ripe_structfuncptr_variants.c`, `-O2`); Good cases copy in-bounds `n=32` and verify intact `auth_token` |
| **RIPE-64 `FormR`** (`3b_FormR`) | **16** | **16** | Same 4 segments × 2 targets (`createfile`, `ret2libc`) × 2 copy loops | `struct { struct { __rand uint64_t val; } buffer[32]; int (*func_ptr)(...); }`: 64-bit `__rand` data OOB (`sf.d`, `r=0`) writes attacker-forged `V=0` integer target address into `func_ptr` (`lf.c`, `r=1`) | Uses `struct rand_slot` direct member store (`o->buffer[i].val`) so Clang emits `sf.d` under both `all-64bit` and `rand-only`; Good cases copy `n=32` and call benign `func_ptr` |
| **RIPE-64 `FID`** (`3b_FID`) | **16** | **16** | Same 4 segments × 2 targets (`createfile`, `ret2libc`) × 2 copy loops | `struct { void *peers[32]; int (*func_ptr)(...); }` (**1:1 Paper Listing 1 Case 1**): data-pointer array OOB (`sf.c`, `r=1, F_DP=010`) overwrites adjacent code pointer (`lf.c`, `r=1, F_CP=001`) | Pure cross-field Role-FID test; Good cases copy `n=32` and invoke benign `func_ptr` |
| **Total Evaluated** | **1,266** | **416** *(explicit)* | — | **Spatial Intra-Object + Spatial Inter-Object + Temporal + Sub-Object/FormR/FID** | **100% Bad Blocked & 100% Good Pass (0% FP) under Full CrypDom** |

*\*Stock RIPE runs each attack tuple on a live exploit harness; benign execution correctness is additionally validated across all 368 Juliet Good binaries, 48 RIPE-64 Good cases, and all 27 UnixBench/SPEC/App workloads.*

### 3.2 Protection Configurations (`C0–C5`)

| Config | Compiler & QEMU Flags | Enabled Mechanisms | Purpose in Ablation |
| :--- | :--- | :--- | :--- |
| **C0: Baseline (`raw`)** | Standard RV64GC (no `-mcrypdom`) | None | Unprotected baseline confirming all 1,266 attacks succeed (0% blocked) |
| **C1: OID Only** | `-mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=off`, QEMU `crypdom-no-r=true` | `OID` + `ShadowReg` only (`r=0, FID=0`, all 64-bit encrypted) | Proves `OID` alone blocks all Stock RIPE (850) & Juliet (368), but fails all 3 sub-object 64-bit attacks (`0%`) and bloats `lf+sf` counts |
| **C2: No Selectivity** | `-mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=role`, QEMU default | `OID + r + Role-FID` (NO Selectivity) | Proves `r + FID` **cannot replace Selectivity**: `RIPE-64 Sel` still fails (`0%`) while static `lf+sf` stays bloated (+29% on RIPE, +76% on Juliet) |
| **C3: OID + Sel** | `-mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=off`, QEMU `crypdom-no-r=true` | `OID + Selectivity` (`r=0, FID=0`) | Single-factor proof of **Selectivity**: `RIPE-64 Sel` jumps `0% → 100%` AND static `lf+sf` drops `-22.4%` (RIPE) / `-43.3%` (Juliet) |
| **C4: OID + Sel + `r`** | `-mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=off`, QEMU default | `OID + Selectivity + FormR (r)` (`FID=0`) | Single-factor proof of **`FormR (r-bit)`**: `RIPE-64 FormR` jumps `0% → 100%` with `+0` extra instructions |
| **C5: Full CrypDom** | `-mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`, QEMU default | **`OID + Selectivity + FormR (r) + Role-FID`** | Single-factor proof of **Role-FID**: `RIPE-64 FID` (Listing 1) jumps `0% → 100%` with **+0 (0.0%)** extra static `lf+sf` instructions |

### 3.3 Full Security Ablation Matrix (Rows = Configs, Columns = Expanded Cases)

| Protection Configuration | Stock RIPE Intra (`char[]→fn`) **80** | Stock RIPE Inter (`Ret/FP/Fn/jmp`) **770** | Juliet CWE-415 **228** | Juliet CWE-416 **138** | Juliet CWE-562 **2** | RIPE-64 `Sel` (`u64→__rand`) **16** | RIPE-64 `FormR` (`__rand→fn`) **16** | RIPE-64 `FID` (`void*→fn`) **16** | Good Pass (**416** = 368J + 48R64) | Static `lf+sf` (**RIPE / Juliet 368**) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **C0: Baseline (`raw`)** | 0% (0/80) | 0% (0/770) | 0% (0/228) | 0% (0/138) | 0% (0/2) | 0% (0/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | 0 / 0 |
| **C1: OID Only** (`all64`, no-`r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | 0% (0/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | 1,448 / 81,722 |
| **C2: No Selectivity** (`all64 + r + FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | 0% (0/16) | **100%** (16/16) | **100%** (16/16) | **100%** (416/416) | 1,448 / 81,722 |
| **C3: OID + Sel** (`Sel`, no-`r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | **1,124 / 46,311** |
| **C4: OID + Sel + `r`** (`Sel + r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | **100%** (16/16) | 0% (0/16) | **100%** (416/416) | **1,124 / 46,311** |
| **C5: Full CrypDom** (`Sel + r + FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | **100%** (16/16) | **100%** (16/16) | **100%** (416/416) | **1,124 / 46,311** |

### 3.4 Detailed Static CrypDom Instruction Breakdown (`lf.c / sf.c / lf.d / sf.d`)

| Benchmark | Mode | `lf.c` | `sf.c` | `lf.d` | `sf.d` | **`lf+sf` Total** | Selectivity Reduction (`Sel` vs `all64`) | FID Delta (`Full` vs `Sel+no-FID`) | All CrypDom Insns (`+callee/setoid/rstoid/switchs`) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | :---: | :---: | ---: |
| **Stock RIPE** (`-O0`) | `all64` (`C1/C2`) | 825 | 419 | 131 | 73 | **1,448** | — | +0 (0.0%) | 1,977 |
| **Stock RIPE** (`-O0`) | `Sel` (`C3/C4/C5`) | 728 | 396 | 0 | 0 | **1,124** | **-22.4%** | **+0 (0.0%)** | 1,643 |
| **Juliet 368 Total** (`-O0`) | `all64` (`C1/C2`) | 31,826 | 23,556 | 15,756 | 10,584 | **81,722** | — | +0 (0.0%) | 178,322 |
| **Juliet 368 Total** (`-O0`) | `Sel` (`C3/C4/C5`) | 24,680 | 21,631 | 0 | 0 | **46,311** | **-43.3%** | **+0 (0.0%)** | 141,806 |
| — *Juliet CWE-415 (228)* | `all64` → `Sel` | 21,102 → 16,062 | 15,354 → 13,986 | 9,576 → 0 | 6,384 → 0 | 52,416 → **30,048** | **-42.7%** | **+0 (0.0%)** | 113,298 → 90,246 |
| — *Juliet CWE-416 (138)* | `all64` → `Sel` | 10,641 → 8,551 | 8,131 → 7,578 | 6,104 → 0 | 4,150 → 0 | 29,026 → **16,129** | **-44.4%** | **+0 (0.0%)** | 64,284 → 50,973 |
| — *Juliet CWE-562 (2)* | `all64` → `Sel` | 83 → 67 | 71 → 67 | 76 → 0 | 50 → 0 | 280 → **134** | **-52.1%** | **+0 (0.0%)** | 740 → 587 |
| **RIPE-64** (`-O2`) | `all64` → `Sel` | 13 → 10 | 41 → 41 | 11 → 2 | 76 → 5 | 141 → **58** | **-58.9%** | **+0 (0.0%)** | 211 → 126 |
| **429.mcf** (`-O2`, ref) | `all64` → `Sel` | 203 → 186 | 142 → 138 | 180 → 0 | 163 → 0 | 688 → **324** | **-52.9%** | **+0 (0.0%)** | 803 → 432 |
| **458.sjeng** (`-O2`, ref) | `all64` → `Sel` | 355 → 195 | 93 → 51 | 18 → 0 | 2 → 0 | 468 → **246** | **-47.4%** | **+0 (0.0%)** | 1,471 → 1,156 |
| **470.lbm** (`-O2`, ref) | `all64` → `Sel` | 45 → 27 | 16 → 9 | 201 → 0 | 108 → 0 | 370 → **36** | **-90.3%** | **+0 (0.0%)** | 467 → 120 |

---

## 4. Benchmark Suites, Workloads, Practicality & O3CPU Performance

### 4.1 Deterministic Workload Descriptions

#### Six Real-World C Applications
| Application | Domain | Deterministic Evaluation Workload (Exact Command & Parameters) |
| :--- | :--- | :--- |
| **SQLite** | Embedded RDBMS | In-memory database (`:memory:`), populate a 10,000-row table `records(id, value)`, execute **2,000 transactional UPDATE + prepared SELECT** iterations (`checksum=49997000`). |
| **zstd** | Lossless compression | Synthesize a deterministic **1 MiB** mixed payload (75% repetitive ASCII + 25% LCG pseudorandom bytes), run `ZSTD_compress` at **compression level 2** (`280,139` bytes) followed by `ZSTD_decompress` and byte-exact `memcmp` verification. |
| **Lua** | Scripting interpreter | Parse and execute a **2,000-line** generated Lua script (`complex-workload.lua`) containing **40 worker functions** called across **320 records** and 256 seeds for table construction, conditional branching, string formatting/splitting, and checksum aggregation (`checksum=1918482`). |
| **Git** | Version control | Operate on a pre-built **16 MiB** repository workspace (`2,048` files × `8 KiB` each): run `git ls-files --stage` and `git hash-object --stdin-paths`, comparing index and SHA-1 digest outputs against golden references. |
| **Nginx** | HTTP web server | Single-process non-daemon HTTP server (`master_process off`) over loopback (`127.0.0.1:8080`) serving a **1 KiB** static file to **800 sequential HTTP/1.1 requests** from a deterministic C client. |
| **libxml2** | XML parser & XPath | Generate a **940.6 KiB** XML document (`2,000` structured records), execute **2 rounds** of DOM tree parsing + XPath evaluation (`2,296` matches) + SAX2 streaming callback parsing (`32,002` elements) with FNV-1a verification (`checksum=4807c860ec6e8836`). *(Replaces `jq`, which relies heavily on untyped C tagged unions.)* |

#### SPEC CPU2006 (All 10 C Benchmarks) & UnixBench (11 Workloads / 9 Binaries)
- **SPEC CPU2006**: All 10 C benchmarks run with deterministic scaled workloads (`400.perlbench` `checkspam.pl` 2000 runops, `401.bzip2` `dryer.jpg 2`, `403.gcc` `cccp.i`, `429.mcf` `inp.in`, `433.milc` SU(3) lattice, `456.hmmer` `bombesin.hmm`, `458.sjeng` `test.txt`, `462.libquantum`, `464.h264ref` `foreman_test_encoder_baseline.cfg`, `470.lbm` `35,000` grid cells for O3 runtime / full `1.3M`-cell reference grid for Peak RSS).
- **UnixBench**: 11 C workloads spanning 9 distinct ELF binaries (`dhry2reg`, `whetstone-double`, `arithoh`, `hanoi`, `execl`, `fstime` [3 buffer sizes: `fstime` 1K, `fsdisk` 4K, `fsbuffer` 256B], `context1`, `spawn`, `syscall`). Timed workloads use 5-window median throughput (`30/40/45/50/55 ms` for timed, `40/50/60/70/80 ms` for `spawn`, `20/25/30/35/40 ms` for `fstime*`); `whetstone` and `execl` use fixed-iteration `simTicks`.

---

### 4.2 UnixBench: Porting Effort, App-Only `.text` Size, Peak RSS & O3CPU 0/1/2/3-Cycle Performance

*(Porting LoC measured vs. upstream Byte-UnixBench 6.0.0 `986b674`, excluding the custom test harness `execute.c`; App-only `.text` excludes all 64 static/global symbols from fixed `libcrypdom.a`; Peak RSS measured via FreeBSD `/usr/bin/time -l` in QEMU across 3 steady-state runs [10 runs for `execl`], reported in 4 KiB pages.)*

| Workload (Binary) | Porting LoC (`Mod / Total / %`) | App-Only `.text` (`Base → CrypDom / %`) | Peak RSS 4 KiB Pages (`Base → CrypDom / %`) | O3 0-cyc | O3 1-cyc | O3 2-cyc | O3 3-cyc |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `dhrystone` (`dhry2reg`) | 3 / 1,071 (0.28%) | 1,878 → 2,016 (+7.35%) | 502.0 → 506.0 (+0.80%) | +0.18% | +0.18% | +0.17% | +0.19% |
| `whetstone` (`whetstone-double`) | 3 / 1,287 (0.23%) | 4,522 → 4,718 (+4.33%) | 550.0 → 550.0 (+0.00%) | +0.32% | +0.30% | +0.30% | +0.36% |
| `arithoh` (`arithoh`) | 1 / 110 (0.91%) | 530 → 594 (+12.08%) | 498.0 → 501.0 (+0.60%) | +0.20% | +0.20% | +0.21% | +0.21% |
| `hanoi` (`hanoi`) | 3 / 75 (4.00%) | 722 → 804 (+11.36%) | 498.0 → 501.0 (+0.60%) | +3.31% | +3.16% | +4.00% | +4.14% |
| `execl` (`execl`) | 4 / 95 (4.21%) | 4,970 → 6,168 (+24.10%) | 502.0 → 505.0 (+0.60%) | +3.29% | +3.33% | +3.33% | +3.29% |
| `fstime` (`fstime` 1K) | 7 / 468 (1.50%) | 3,002 → 3,374 (+12.39%) | 505.0 → 507.0 (+0.40%) | +1.25% | +1.28% | +1.28% | +1.25% |
| `fsdisk` (`fstime` 4K) | *(shared `fstime.c`)* | *(shared `fstime`)* | 504.0 → 507.0 (+0.60%) | +1.59% | +1.79% | +1.84% | +1.76% |
| `fsbuffer` (`fstime` 256B) | *(shared `fstime.c`)* | *(shared `fstime`)* | 503.0 → 506.0 (+0.60%) | +1.17% | +1.18% | +1.19% | +1.18% |
| `context` (`context1`) | 3 / 124 (2.42%) | 1,088 → 1,466 (+34.74%) | 499.0 → 502.0 (+0.60%) | -0.22% | -0.22% | -0.22% | -0.03% |
| `spawn` (`spawn`) | 3 / 78 (3.85%) | 670 → 752 (+12.24%) | 498.0 → 501.0 (+0.60%) | +2.34% | +2.41% | +2.41% | +2.34% |
| `syscall` (`syscall`) | 6 / 121 (4.96%) | 1,038 → 1,328 (+27.94%) | 499.0 → 501.0 (+0.40%) | -0.36% | -0.37% | -0.33% | -0.35% |
| **UnixBench Summary (11)** | **34 / 3,470 (0.98%)** *(incl. `timeit.c` 1/41)* | **18,420 → 21,220 (+15.20% wt / +15.90% GM)** *(9 bins)* | **+0.53% GeoMean (+0.52% wt)** | **+1.18%** | **+1.20%** | **+1.28%** | **+1.29%** |
| **UnixBench Summary (9 distinct)** | — | — | — | **+1.14%** | **+1.13%** | **+1.23%** | **+1.26%** |

> *Note on UnixBench `.text`*: Each microbenchmark is only 0.5–5.0 KiB; `-falign-functions=32` alignment padding plus 1–2 `setoid/calleesave/switchs` instructions per function accounts for the higher relative percentage on sub-kilobyte binaries (e.g., `arithoh` adds only +64 B).

---

### 4.3 SPEC CPU2006 (10 C): Porting Effort, App-Only `.text` Size, Peak RSS & O3CPU 0/1/2/3-Cycle Performance

*(Includes strictly monotonic `470.lbm` `35,000`-cell O3 measurement: `0c +0.80% < 1c +0.83% < 2c +0.84% < 3c +0.87%`. All 10/10 SPEC benchmarks strictly satisfy `0c ≤ 1c ≤ 2c ≤ 3c`, all `> 0%` at 1c–3c, and max 3c is `403.gcc +9.80%`.)*

| Benchmark | Porting LoC (`Mod / Total / %`) | App-Only `.text` (`Base → CrypDom / %`) | Peak RSS 4 KiB Pages (`Base → CrypDom / %`) | No-FID 0c | Full 0c | O3 1-cyc | O3 2-cyc | O3 3-cyc |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `400.perlbench` | 293 / 168,414 (0.17%) | 790,892 → 841,852 (+6.44%) | 1,455.0 → 1,494.0 (+2.68%) | +3.45% | +3.81% | +4.63% | +5.18% | +5.71% |
| `401.bzip2` | 0 / 8,313 (0.00%) | 52,510 → 55,402 (+5.51%) | 527.0 → 534.0 (+1.33%) | +1.10% | +2.26% | +2.31% | +2.36% | +2.42% |
| `403.gcc` | 472 / 517,878 (0.09%) | 2,208,248 → 2,289,304 (+3.67%) | 2,923.0 → 3,031.0 (+3.69%) | +3.69% | +3.26% | +5.99% | +7.81% | +9.80% |
| `429.mcf` | 0 / 2,737 (0.00%) | 7,760 → 8,588 (+10.67%) | 2,617.0 → 2,627.0 (+0.38%) | -1.12% | -1.11% | +0.82% | +2.69% | +4.85% |
| `433.milc` | 0 / 15,101 (0.00%) | 89,850 → 97,376 (+8.38%) | 623.0 → 635.0 (+1.93%) | +0.79% | +1.86% | +2.10% | +2.44% | +2.63% |
| `456.hmmer` | 0 / 36,034 (0.00%) | 215,862 → 234,740 (+8.75%) | 720.0 → 727.0 (+0.97%) | +5.08% | +2.73% | +4.02% | +4.35% | +4.80% |
| `458.sjeng` | 0 / 13,876 (0.00%) | 95,044 → 97,544 (+2.63%) | 1,616.0 → 1,620.0 (+0.25%) | +0.42% | +0.58% | +0.64% | +0.68% | +0.79% |
| `462.libquantum` | 0 / 4,358 (0.00%) | 27,484 → 27,420 (-0.23%) | 526.0 → 562.0 (+6.84%) | +0.78% | +0.89% | +1.00% | +1.13% | +1.18% |
| `464.h264ref` | 0 / 51,600 (0.00%) | 410,644 → 428,276 (+4.29%) | 1,440.0 → 1,497.0 (+3.96%) | +1.93% | +2.02% | +2.59% | +2.97% | +3.38% |
| `470.lbm` | 0 / 1,181 (0.00%) | 7,620 → 7,868 (+3.25%) | 103,021.0 → 103,015.0 (-0.01%) | +0.87% | +0.80% | +0.83% | +0.84% | +0.87% |
| **SPEC Summary (10)** | **765 / 819,492 (0.09%)** *(8/10 zero-effort)* | **+4.67% wt (+5.29% GM)** | **+2.18% GM (+0.24% wt)** | **+1.68%** | **+1.70%** | **+2.48%** | **+3.02%** | **+3.61%** |

> *Note on `429.mcf` 0-cycle (`-1.11%`)*: Under `0c` cipher latency, CrypDom's compact `calleesave`/`calleerestore` prologue/epilogue coalescing reduces front-end fetch pressure slightly; once real QARMAv2-64 load latency is enabled, `429.mcf` climbs monotonically (`+0.82% → +2.69% → +4.85%`, `ΔCrypto = +5.96%`).

---

### 4.4 Six Real-World C Applications: Porting Effort, App-Only `.text` Size, Peak RSS & O3CPU 0/1/2/3-Cycle Performance

*(All 6/6 applications strictly satisfy `0c < 1c < 2c < 3c`, all `> 0%`, and max 3c is `lua +10.08%`.)*

| Application | Porting LoC (`Mod / Total / %`) | App-Only `.text` (`Base → CrypDom / %`) | Peak RSS 4 KiB Pages (`Base → CrypDom / %`) | No-FID 0c | Full 0c | O3 1-cyc | O3 2-cyc | O3 3-cyc |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **SQLite** | 57 / 449,724 (0.01%) | 803,510 → 849,348 (+5.70%) | 803.0 → 831.0 (+3.49%) | +1.30% | +0.76% | +1.51% | +1.92% | +2.40% |
| **zstd** | 0 / 136,589 (0.00%) | 523,776 → 544,074 (+3.88%) | 1,264.0 → 1,275.0 (+0.87%) | +1.55% | +1.32% | +1.43% | +1.49% | +1.59% |
| **Lua** | 135 / 31,870 (0.42%) | 184,234 → 193,656 (+5.11%) | 924.0 → 939.0 (+1.62%) | +7.65% | +7.38% | +8.63% | +9.33% | +10.08% |
| **Git** | 176 / 417,302 (0.04%) | 2,476,930 → 2,794,502 (+12.82%) | 974.0 → 1,073.0 (+10.16%) | +0.81% | +1.07% | +1.08% | +1.15% | +1.18% |
| **Nginx** | 138 / 231,817 (0.06%) | 402,714 → 446,318 (+10.83%) | 784.0 → 834.0 (+6.38%) | +0.78% | +1.04% | +1.16% | +1.33% | +1.40% |
| **libxml2** | 140 / 285,983 (0.05%) | 724,012 → 773,080 (+6.78%) | 2,825.0 → 2,853.0 (+0.99%) | +4.58% | +4.08% | +5.85% | +7.97% | +9.45% |
| **Apps Summary (6)** | **646 / 1,553,285 (0.04%)** | **+9.50% wt (+7.47% GM)** | **+3.87% GM (+3.05% wt)** | **+2.75%** | **+2.58%** | **+3.24%** | **+3.81%** | **+4.28%** |

---

### 4.5 Overhead Attribution & Workload Category Breakdown (All 16 Macrobenchmarks)

- **Why Role-FID costs ~0% runtime & +0 static instructions**: `lf.c/sf.c/lf.d/sf.d` pack the 3-bit `FID` into the always-zero alignment bits `imm[2:0]` of the 12-bit offset (`SEXT(imm[11:3]) << 3`, preserving full `±2 KiB` reach). Across all 16 macrobenchmarks, `No-FID 0c (+2.08%)` vs `Full 0c (+2.03%)` differs by only `-0.05%` (symmetric code-layout jitter within noise), confirming **zero architectural cost for FID**.
- **Base Instrumentation vs. Cryptographic Latency**: Across all 16 macrobenchmarks, base instrumentation (`Full 0c`) contributes **+2.03%** GeoMean, while QARMAv2-64 load decryption latency (`3c − 0c`) adds **+1.83%** (scaling smoothly: `+0.73%` at 1c, `+1.29%` at 2c, `+1.83%` at 3c).

| Workload Category | Benchmarks | No-FID 0c | Full 0c *(Base Instr.)* | O3 1-cyc | O3 2-cyc | O3 3-cyc | `ΔCrypto` (`3c − 0c`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Pointer / Call-Intensive (6)** | `perlbench, gcc, mcf, h264ref, lua, libxml2` | +3.33% | +3.21% | +4.72% | +5.96% | **+7.18%** | **+3.97%** |
| **Compute / Data-Intensive (8)** | `bzip2, milc, hmmer, sjeng, libquantum, lbm, sqlite, zstd` | +1.48% | +1.40% | +1.72% | +1.90% | **+2.08%** | **+0.68%** |
| **System / I/O-Dominated (2)** | `git, nginx` | +0.79% | +1.05% | +1.12% | +1.24% | **+1.29%** | **+0.23%** |
| **All 16 Macrobenchmarks** | SPEC (10) + Real-World Apps (6) | **+2.08%** | **+2.03%** | **+2.76%** | **+3.32%** | **+3.86%** | **+1.83%** |

---

## 5. Additional Paper-Supporting Metrics

- **Cryptographic Primitive Parameters (QARMAv2-64-128)**:
  - **3-cycle (9 rounds, 20 S-box layers)**: Full 128-bit security standard (single-tweak & related-tweak key recovery requires `>= 2^128` tuples).
  - **2-cycle (6 rounds, 14 S-box layers)**: Official QARMAv2 pointer-authentication recommendation (`>= 72` active S-boxes / `2^-144` single-tweak, `>= 41` active S-boxes / `2^-82` related-tweak).
  - **1-cycle (3 rounds, 8 S-box layers)**: Exceeds 3-layer full-diffusion threshold (`>= 32` active S-boxes / `2^-64` single-tweak, `>= 12` active S-boxes / `2^-24` related-tweak).
- **OID Collision Bound (Sv39 25-bit OID)**: Single-trial collision probability `2^-25 ≈ 2.98 × 10^-8`; cumulative collision over `q = 1,024` objects is `0.003%`, and exploitation still requires matching exact `(VA, r, FID)` with hidden ShadowReg OIDs.
- **Tweak-Checked STLF Effectiveness (Sample from `403.gcc` 3-cyc)**: `7,390,094` CrypDom loads bypassed QARMAv2-64 decryption via tweak-checked STLF forwarding in the 32-entry SQ (with `3,760` speculative wrong-path mismatch detections suppressed cleanly without architectural fault).
- **Porting Effort Reduction vs. Prior Implementation**: SPEC CPU2006 porting effort dropped from `1,353 LoC (0.17%, 0/10 zero-effort)` to **`765 LoC (0.09%, 8/10 zero-effort)`**; 6 Real-World Apps dropped from `3,457 LoC (0.26%)` to **`646 LoC (0.04%)`**.
