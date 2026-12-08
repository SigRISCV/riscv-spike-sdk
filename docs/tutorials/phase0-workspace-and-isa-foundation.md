# Phase 0 技术教程：CrypDom 全栈工程底座与 ISA 规范重构

> 对应里程碑：**M0（Phase 0）**
> 目标仓库：`riscv-spike-sdk-new`（`crypdom` 分支）

---

## 1. 相对旧版 `SigRISCV` 的核心工程改进

### 1.1 仓库治理与分支收敛
- **旧版痛点**：
  - 根仓库与子模块混用 HTTPS 与 SSH（如 `RIPE` 使用 `https://`），导致远端同步不便。
  - `qemu`、`gem5`、`llvm-project` 衍生出 `sigriscv`、`overhead`、`calleepush`、`memcpy-for-O1` 等多个分叉分支，其中 `overhead` 靠硬编码注释掉 QARMA 函数实现，极易与主分支漂移。
  - 构建规则全部堆砌在 660+ 行的单一 `Makefile` 中。
- **新版 CrypDom 方案**：
  - 所有 13 个 SigRISCV 仓库统一采用 **SSH URL**（`git@github.com:SigRISCV/*.git`），并全部收敛至单一 **`crypdom`** 分支（通过 `--reference --dissociate` 快速克隆，零 alternates 残留）。
  - 核心硬件/OS/编译器仓库（`opensbi`、`qemu`、`gem5`、`freebsd`、`llvm-project`、`gdb`）均从**干净上游基线**切出，避免历史包袱；Benchmark 仓库（`RIPE`、`juliet-test-suite-c`、`unixbench`、`coremark`、`lmbench`、`spec2006`）继承已有 FreeBSD RISC-V 移植成果，保证开箱兼容。
  - 将构建系统拆分为 4 个职责清晰的模块：`mk/toolchain.mk`、`mk/freebsd.mk`、`mk/simulators.mk`、`mk/benchmarks.mk`，并将 gem5 构建目录完全隔离在 `build/gem5/`，不再污染源码树。

### 1.2 单一事实 ISA 规范（`docs/crypdom-isa-spec.md`）的关键设计跃迁
相比旧版 `SigRISCV`，我们在 Phase 0 冻结的 CrypDom ISA 规范做出了 6 项面向**安全性、性能与 O3CPU 友好性**的底层革新：

1. **严格对齐论文两级域模型（OID + FID + Form `r`）**：
   - 将旧版 24-bit 顺序递增计数器升级为 **25-bit 片上随机 PRNG OID** + **1-bit 独立有效位 `V`**（26-bit `ShadowReg`），严格匹配 Sv39 的 25 个未使用地址高位。
   - **保留 `OID = 0` 永不分配**：使规范空指针 `NULL`（`V=0, OID=0, addr=0`）与 `rtld-elf` 分配的 `(V=1, OID!=0, addr=0)` 句柄在 64-bit 打包空间中天然互斥，同时彻底堵死 `NULL + attacker_offset` 绕过漏洞。
   - 在 `LF.D/SF.D/LF.C/SF.C` 的 `imm[2:0]` 中编码 **3-bit FID**、`imm[11:3]` 编码 **9-bit 8 字节对齐缩放偏移**（±2 KB），硬件严格执行 8 字节对齐检查；1-bit 形态位 `r` 纳入 128-bit QARMAv2-64 tweak 的 bit 67。
2. **零标准扩展冲突的指令编码空间**：
   - 旧版占用 `OPC_MISC_MEM` 与 `OPC_STORE` 的未用 `funct3`，存在与未来 RISC-V 标准扩展冲突的风险。
   - 新版将精确 **9 条核心指令**全部安放在 RISC-V 官方保留的自定义空间 **`OPC_CUSTOM_0` (`0x0B`)** 与 **`OPC_CUSTOM_2` (`0x5B`)**。
3. **彻底废弃 `ENCMAP` 与 `HASHSIG` CSR（O3CPU 原生友好）**：
   - 旧版 `ss.id`/`ls.map` 读写全局非重命名 CSR `ENCMAP`，导致 MinorCPU 出现 `old_encmap` hack 且几乎无法支持 O3CPU 乱序执行。
   - 新版 `CALLEESAVE/CALLEERESTORE` 直接以重命名内部微寄存器 `u_vmap` 传递位图，且 `V`-bitmap 全程加密并校验高 51 位为 0（51-bit 隐式认证）。
   - `SWITCHS` 去掉 `HASHSIG`，仅需 **1 个 64-bit `CD_EXIT_PC` + 1 bit `CDCSR.EN`**（8 字节硬件状态，单周期切换），配合 Clang `__raw` 函数与 `libcrypdom` 实现零额外硬件开销的外部回调支持。
4. **统一的 `PT_RISCV_CRYPDOM` ELF 元数据格式**：
   - 用单一紧凑的 24 字节 `crypdom_init_record_t` 数组取代旧版 10+ 个碎片化 `.sig_*` 段，同时原生支持 `FID`、`form_r`（`__rand` 全局敏感变量）与 TLS。

---

## 2. M0 自动化验收结果

- **SSH 与分支校验**：13/13 SigRISCV 子模块均为 `git@github.com:SigRISCV/...`、`crypdom` 分支、0 个 alternates 残留。
- **Baseline 全栈编译**：LLVM 22（Clang + LLD）、QEMU 10.1.50、OpenSBI v1.7、FreeBSD 16.0（world + kernel + GPT 磁盘镜像）、gem5 v25.1.0.0（`gem5.opt`）全部一次编译通过。
- **自动化启动验证**：`scripts/verify-qemu-boot.py` 在 QEMU 上成功引导 OpenSBI + FreeBSD 16.0-CURRENT 进入交互 Shell 并执行 `uname -a` 通过。
