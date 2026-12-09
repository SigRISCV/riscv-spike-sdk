# Phase 4 技术教程：gem5 RISC-V CrypDom 全流水线重构与乱序（O3CPU）原生支持

> **阶段范围**：Milestone **M9**（gem5 RISC-V CrypDom ISA、`CCRegClass` 物理寄存器重命名、QEMU 逐比特差分验证）+ Milestone **M10**（`MinorCPU` & `O3CPU` 参数化 QARMAv2-64 流水线延迟、分支误预测 Squash 压测、FreeBSD 16.0 快照验证与早期性能金丝雀）。
> **涉及仓库**：`repo/gem5`（`crypdom` 分支）与根 SDK（`crypdom` 分支）。

---

## 1. 新旧架构核心对比（Legacy SigRISCV vs. CrypDom）

在旧版 `SigRISCV` 的 gem5 实现中，设计高度耦合于顺序核（`MinorCPU`）与 CSR 寄存器文件，不仅难以扩展到乱序执行（`O3CPU`），还被迫维护额外的 `overhead` 分支来测延迟。本次 Phase 4 重构彻底解决了这些根源问题：

| 维度 | 旧版 SigRISCV (`sigriscv` / `overhead`) | 新版 CrypDom (`crypdom` 单分支) | 带来的工程与性能收益 |
| :--- | :--- | :--- | :--- |
| **ShadowReg 存储与重命名** | 直接塞进 `MiscReg`（CSR）数组，每条指令 `readMiscReg`/`setMiscReg` | 复用 gem5 原生 **`CCRegClass`（33 个逻辑寄存器 `sr0..sr31` + `sr_ureg0`）**，在 `RiscvO3CPU` 上配置独立 `numPhysCCRegs = 256` | **零改动**接入 `MinorCPU::Scoreboard` 与 `O3CPU::UnifiedRenameMap` / `PhysRegFile`；分支误预测 Squash 自动精确回滚 ShadowReg，不挤占 `numPhysIntRegs` |
| **ShadowReg 自动清零** | 手动在 `decoder.isa` 逐条修改几十条指令，极易漏掉压缩/原子/浮点转整型指令 | 在 `formats/basic.isa` 实现 Python 元编程 `cdAutoClearSr()`，自动扫描写 GPR 的语义代码并注入 `SrDest = 0;`，豁免原地 `c_addi`/`c_addi16sp` | 100% 覆盖 RV64GC + Compressed + AMO + FP-to-Int + CSR 读，且避免 `c.addi`/`c.addi16sp` 产生无用 CCReg 读写 |
| **U-mode / S-mode / SWITCHS 切换** | 每次 `SWITCHS` 与异常切换散落多处特殊逻辑，与 O3 乱序冲突 | 统一状态机 **`ISA::syncCrypDomActiveState()`**：仅在 `_cdActive` 翻转时批量同步 `CCRegClass[1..31] <-> MISCREG_CD_GPR_SR1..31`，并在 `O3::Commit::commitInsts()` 包裹 `noSquashFromTC` | `Atomic`/`Timing`/`Minor`/`O3` 四核语义 100% 一致，消除 O3 提交期误触发 `squashFromTC` 的隐蔽 Bug |
| **`CD_EXIT_PC` 自动返回（EN: 0→1）** | 仅考虑顺序执行，若在 O3 推测执行路径上改写 `CDCSR` 会破坏架构态 | **`CrypDomSwitchReturnFault : public ReExec`**：`jalr`/`c.jr`/`c.jalr` 命中 `CD_EXIT_PC` 时返回轻量级提交期重执行事件，在 ROB 头部非推测原子恢复 `EN=1` 与全部 `ShadowReg` | 普通返回零开销；O3 错误推测路径上命中 `CD_EXIT_PC` 被 Squash 后**零副作用** |
| **`CALLEESAVE` / `CALLEERESTORE`** | 依赖自定义 CSR 暂存，序列化且难于流水化 | **CSR-free `Ureg0` 重命名微操作宏**：`CdVmapPackMicro` → `CdCsSaveRegMicro` → `CdVmapStoreMicro` 与 `CdVmapLoadMicro` → `CdCsRestoreRegMicro`（`rs1` 自恢复自动延迟至最后一条微操作） | 完全支持 2-phase Timing/Minor/O3 内存访问，多条寄存器存储/加载可在 LSQ 中并发流水执行 |
| **加密/解密延迟建模** | 硬编码常量 + 维护单独 `overhead` 分支关闭加密；包含 `ENCMAP`/`HASHSIG` 复杂路径 | 单一 `crypdom` 分支 + 运行时 CLI 参数（`--crypdom`, `--crypdom-rounds 9/6/3`, `--crypdom-dec-latency`, `--crypdom-enc-latency`, `--crypdom-bypass-cipher`）；同时支持 **`MinorCPU::LSQ`** 与 **`O3CPU::LSQUnit`** | 零冗余分支；Baseline/普通 `LD`/`SD` 零周期影响；支持 3/2/1/0-cycle 全维度敏感性分析 |

---

## 2. 关键技术创新详解

### 2.1 用 gem5 原生 `CCRegClass` 实现零侵入 O3 物理寄存器重命名

在 RISC-V 中，`CCRegClass` 默认长度为 0（因为 RISC-V 没有条件码标志位寄存器）。我们在 `src/arch/riscv/regs/int.hh` 中将其复用为 CrypDom 的 26-bit `ShadowReg`（`V:1 || OID:25`）物理重命名寄存器类：

```cpp
inline constexpr RegClass ccRegClass(CCRegClass, CCRegClassName,
                                     int_reg::NumRegs, debug::IntRegs);
```

并在 `src/arch/riscv/RiscvCPU.py` 中为 `RiscvO3CPU` 单独配置 `numPhysCCRegs = 256`。这里有三个非常关键的工程细节：

1. **操作数排序优先级（Sort Priority `20..25`）**：
   gem5 的 RISC-V 模板（`generateDisassembly()`、`branchTarget()`）假设 `destRegIdx(0)` 和 `srcRegIdx(0..1)` 始终是整型寄存器（`IntReg` 优先级 `1..4`）。在 `src/arch/riscv/isa/operands.isa` 中，所有 `Sr*`（`SrRd`, `SrRs1`, `SrRc1`, `SrRp1`, `SrRa`, `SrSp` 等）都设为优先级 `20..25`，因此所有 `Sr*` 操作数都会自动排在整型操作数之后，**不会破坏任何现有反汇编或分支目标计算逻辑**。
2. **`x0` 零寄存器映射为 `RegId()`（`InvalidRegClass`）**：
   `SrReg.regId()` 模仿 `IntReg`，当寄存器号为 0 时返回 `RegId()`。经实测验证，gem5 的 `SimpleCPU`、`MinorCPU` 与 `O3CPU` 的 `getRegOperand`/`setRegOperand` 均对 `InvalidRegClass` 返回 0 并忽略写入，从而天然保证 `SR[x0] == 0` 且不消耗物理寄存器与依赖边。
3. **编译期元编程 `cdAutoClearSr()`**：
   在 `src/arch/riscv/isa/formats/basic.isa` 中通过正则匹配目标 GPR 赋值（`Rd`/`Rc1`/`Rp1`/`Rp2`/`ra`），若指令未显式传播 `Sr*` 且不属于原地指针偏移（`c_addi`, `c_addi16sp`），自动追加 `SrDest = 0;`。只需在 `decoder.isa` 中显式写出 12 条传播规则（`addi`, `c_addi4spn`, `c_mv`, `add`, `c_add`, `sub`, `c_sub`, `auipc`, `jal`, `c_jal`, `jalr`, `c_jalr`），其余全部 RV64GC/压缩/原子/浮点转整型/CSR 指令全部自动清零，绝无遗漏。

---

### 2.2 活跃态快照同步与 O3 `Commit` 期 `noSquashFromTC` 守卫

CrypDom 的核心架构语义之一是：**在 S/M 态或 `SWITCHS` 冻结态（`CDCSR.EN == 0`）下，`ShadowReg[1..31]` 必须保持冻结不变；当通过 `sret`/`mret` 或 `CD_EXIT_PC` 回到活跃用户态（`PRIV == U && CDCSR.EN == 1`）时，全部 31 个 `ShadowReg` 立即恢复活跃。**

我们用单一状态机 `ISA::syncCrypDomActiveState()`（挂载在 `MISCREG_PRV` 和 `MISCREG_CDCSR` 写回调上）统一处理所有切换：
- **`_cdActive: true → false`**（异常陷入、中断、`SWITCHS`）：将当前提交的 `ccRegClass[1..31]` 拍快照存回 `miscRegFile[MISCREG_CD_GPR_SR1..31]`；此后内核或 raw 函数执行普通指令时修改 `ccRegClass` 不会污染已冻结的快照。
- **`_cdActive: false → true`**（`sret`/`mret` 返回活跃用户进程、或 `CD_EXIT_PC` 返回）：将 `miscRegFile[MISCREG_CD_GPR_SR1..31]` 批量写回 `ccRegClass[1..31]`。

**关键坑点与修复（`src/cpu/o3/commit.cc`）**：
在 `O3CPU` 中，`sret`/`mret`/`SWITCHS`/`csrw` 均带有 `IsSerializeAfter`，其 `setMiscReg` 延迟到 `Commit::commitInsts()` 的 `head_inst->updateMiscRegs()` 执行。但此时 `O3::ThreadContext::setReg()` 默认会调用 `conditionalSquash()` → `cpu->squashFromTC(tid)`，而此时 `head_inst->staticInst->advancePC(*pc[tid])` 尚未执行，会导致 O3 用旧 PC 误刷流水线！
通过在 `commit.cc` 调用 `head_inst->updateMiscRegs()` 前后保存/置位 `thread[tid]->noSquashFromTC = true`，既将恢复后的 `ShadowReg` 精确写入已提交物理寄存器（由于 `IsSerializeAfter`，后续指令尚未重命名，前后端重命名表一致），又完全消除了误 Squash。

---

### 2.3 Squash-Safe 的 `CD_EXIT_PC` 返回机制（`CrypDomSwitchReturnFault`）

在乱序核上，`ret`（`jalr x0, 0(ra)` / `c.jr ra`）经常在分支预测错误路径上被推测执行。如果直接在 `execute()` 中调用 `setMiscReg(MISCREG_CDCSR, EN=1)`，一旦推测路径未命中或跨分支，就会产生难以处理的同步问题。

我们的方案是定义 `class CrypDomSwitchReturnFault : public ReExec`（`src/arch/riscv/faults.hh/.cc`）：
- 在 `jalr`/`c_jr`/`c_jalr`（以及 `switchs`）中，仅当 `isa->crypdomIsExitTarget(target)` 为真（`enableCrypDom && PRV==U && EN==0 && target==CD_EXIT_PC`）时，返回 `CrypDomSwitchReturnFault(target, rd_idx, link_pc)`；
- 在错误推测路径上，该 Fault 随指令一同被 Squash，**零状态污染**；
- 当指令真正到达 ROB 头部提交时，`Commit::commitHead()` 已置位 `noSquashFromTC = true`，调用 `CrypDomSwitchReturnFault::invoke()`：写回 `link_pc`（若 `rd != 0`）、置位 `CDCSR.EN = 1`（自动触发 `syncCrypDomActiveState()` 恢复全部 31 个冻结的 `ShadowReg`）、将 PC 重定向至 `target` 并清空后续错误推测指令。

---

### 2.4 双核参数化 QARMAv2-64 流水线延迟模型（`MinorCPU` & `O3CPU`）

为严格保证**零架构耦合**且 **Baseline / 普通 `LD`/`SD` 零额外开销**，我们在基类 `StaticInst` 添加虚函数 `isCrypDomLoad()` / `isCrypDomStore()`（默认 `false`），在 `BaseISA` 添加 `crypdomDecLatency()` / `crypdomEncLatency()`（默认 `0`；在 `RiscvISA` 中仅当 `enable_crypdom == true` 时返回配置周期数）：

1. **`MinorCPU::LSQ`（`src/cpu/minor/lsq.hh/.cc`）**：
   - 建模吞吐率为 **1 次/周期** 的流水化 QARMAv2-64 解密单元（每线程维护 `crypdomDecryptNextIssueCycle[tid]`）。
   - 在 **`LSQ::recvTimingResp()`**（D-Cache 返回瞬间）以及 **Store-Buffer Forwarding**（`storeBuffer.forwardStoreData` 之后）立即调用 `prepareCrypDomLoadResponse()`，计算 `crypdomReadyCycle = max(curCycle, nextIssueCycle) + dec_lat`，避免在 `Execute::commit()` 处被顺序提交串行化。
   - 在 `LSQ::findResponse()` 中，若 `curCycle < crypdomReadyCycle` 则暂缓返回；并在 **`LSQ::needsToTick()`** 中保活，防止 MinorCPU 在等待解密流水线期间错误休眠。
   - 存储加密默认 `enc_latency = 0`（论文中与 DTLB 查找完全掩盖），但完整保留了 `enc_latency > 0` 的参数化建模路径。

2. **`O3CPU::LSQUnit`（`src/cpu/o3/lsq.hh`, `lsq_unit.hh/.cc`）**：
   - 在 `LSQUnit::completeDataAccess()`（D-Cache 命中/缺失返回路径）与 `LSQUnit::read()`（Store-to-Load Forwarding 路径）统一查询 `crypdomDecryptDelay(inst)`（同样是 1 次/周期吞吐的流水化 QARMAv2-64 单元）。
   - 当 `cd_delay > 0` 时，拷贝 8-byte 响应包并通过 O3 原生 **`WritebackEvent`** 调度到 `cpu->clockEdge(cd_delay)` 才触发 `writeback()` → `inst->completeAcc(pkt)` 唤醒依赖指令。
   - **关键生命周期修复（`src/cpu/o3/lsq.hh`）**：在 `LSQRequest::packetReplied()` 中增加了 `(!flags.isSet(Flag::WritebackScheduled) || flags.isSet(Flag::WritebackDone))` 守卫，确保若 CrypDom Load 在解密流水线延迟期间被分支误预测 Squash，其 `LSQRequest` 不会提前析构，待 `WritebackEvent::process()` 安全忽略被 Squash 指令后再通过 `writebackDone()` 精确释放，**100% 无内存泄漏与悬空指针**。

---

### 2.5 FreeBSD 16.0 平台修复与秒级快照自动化

在 gem5 v25.1 上跑通完整的 FreeBSD 16.0 系统，顺带修复了上游 gem5 的 3 个平台问题，并构建了极速快照测试流水线：
1. **PLIC 重复 Claim 修复（`src/dev/riscv/plic.cc`）**：FreeBSD 驱动会循环读取 Claim 寄存器直至返回 0；修复 `readClaim` 在存在未完成中断时返回 0 而非重复返回 `lastID`。
2. **VirtIO RNG 与第二块盘 IRQ 冲突修复（`src/python/gem5/components/boards/riscv_board.py`）**：上游 gem5 中 `disk` 与 `rng` 共用 `interrupt_id=0x8`；拆分为 `disk=0x8`, `bench_disk=0x9`, `rng=0xA` 并支持挂载 `bench.img`。
3. **PMP 状态序列化修复（`src/arch/riscv/pmp.hh/.cc`）**：补齐 `PMP::serialize`/`unserialize`，确保快照恢复后 U-mode PMP 权限完整保留。
4. **秒级 FreeBSD 快照（`conf/freebsd_conf/sbin/gem5-init.sh`）**：通过 FreeBSD 内核原生 `init_script=/sbin/gem5-init.sh` 跳过多用户 `/etc/rc` 守护进程，启动完成后调用 `/sbin/m5 checkpoint` 保存通用快照；**在快照之后再挂载 `/bench` 并执行 `/sbin/m5 readfile`**，使得后续整个 Phase 5/6/7 的所有安全与性能基准都能在 <1 秒内从同一个快照恢复并直接运行最新 `bench.img`！

---

## 3. M9 + M10 全量门禁验证结果

运行 `tests/gem5/run_m9_gate.sh` 与 `tests/gem5/run_m10_gate.sh`，所有门禁 100% 通过：

### 3.1 裸机 ISA、逐比特差分与 O3 Squash 压测（4 核 × 3 轮数 = 12 组全通）

- **89 条裸机 ISA 断言**（`crypdom_isa_test.S`）：`Atomic` / `Timing` / `MinorCPU` / `O3CPU` × `r=9, 6, 3` **12/12 PASS**。
- **QEMU vs gem5 逐比特差分预言机**（`diff_crypdom_test.S`，28 处 GPR + ShadowReg + 密文检查点）：`Atomic` / `Timing` / `MinorCPU` / `O3CPU` × `r=9, 6, 3` **0 字节差异（100% Bit-Exact）**。
- **256 轮 Galois-LFSR 分支误预测 Squash 压测**（`squash_stress_test.S`，O3 实测触发 249 次分支误预测、1,807 条在途指令 Squash、10,000+ 条错误路径取指）：错误路径上的非法 `lf.d`/`sf.d`、`rstoid`/`setoid`、`calleerestore`、`switchs` 均被干净回滚，**0 误报异常、0 状态损坏**。
- **严格单调流水线延迟验证（`squash_stress_test.elf`）**：
  - `MinorCPU`：`0-cyc = 43,905` < `r3 (1-cyc) = 44,478` < `r6 (2-cyc) = 45,181` < `r9 (3-cyc) = 45,944`
  - `O3CPU`：`0-cyc = 27,714` < `r3 (1-cyc) = 28,275` < `r6 (2-cyc) = 28,836` < `r9 (3-cyc) = 29,815`

### 3.2 FreeBSD 16.0 M8 端到端全测（54 项 C 测试 × 4 核）

从 FreeBSD 16.0 启动快照恢复运行 `m8_O2`（覆盖指针/结构/数组/递归/函数指针/`qsort`/`setjmp`/`SIGUSR1`/`fork`/`pthread` 并发与红队攻击拦截）：
- `AtomicSimpleCPU`：**54/54 PASS** (`pass=54 fail=0`)
- `TimingSimpleCPU`：**54/54 PASS** (`pass=54 fail=0`)
- `MinorCPU` (`r=9, 3-cycle`)：**54/54 PASS** (`pass=54 fail=0`)
- `O3CPU` (`r=9, 3-cycle`)：**54/54 PASS** (`pass=54 fail=0`)

### 3.3 早期性能金丝雀基准（`tests/gem5/canary_bench.c`：链表遍历 + BST + 递归汉诺塔 + 矩阵乘）

在完整 FreeBSD 16.0 + `L1I 16KiB / L1D 64KiB / L2 256KiB / DDR3-1600` 下实测（所有配置输出校验和 100% 逐比特一致）：

| 配置 | MinorCPU Cycles | MinorCPU 周期开销 | MinorCPU 指令数开销 | O3CPU Cycles | O3CPU 周期开销 | O3CPU 指令数开销 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Baseline (Raw RV64GC)** | 10,518,958 | **1.000x (0.00%)** | +0.00% | 4,950,164 | **1.000x (0.00%)** | +0.00% |
| **CrypDom `0-cycle`（仅 ISA）** | 10,858,860 | **+3.23%** | +1.15% | 4,988,154 | **+0.77%** | +0.49% |
| **CrypDom `r=3` (`1-cycle`)** | 10,896,750 | **+3.59%** | +1.07% | 5,060,976 | **+2.24%** | +0.51% |
| **CrypDom `r=6` (`2-cycle`)** | 10,998,284 | **+4.56%** | +1.07% | 5,075,586 | **+2.53%** | +0.05% |
| **CrypDom `r=9` (`3-cycle`, 满配)** | 11,089,993 | **+5.43%** | +1.07% | 5,123,606 | **+3.50%** | +0.28% |
| **CrypDom `r=9` + `spill=all`** | 11,074,392 | **+5.28%** | +1.08% | 5,126,494 | **+3.56%** | +0.29% |

**关键结论**：
1. 受益于零内存 `SavedSPReg` `CALLEESAVE`/`CALLEERESTORE`、单周期 `SWITCHS` 以及移除 `ENCMAP`/`HASHSIG` 冗余路径，动态提交指令开销仅为 **+1.07%（Minor）/ +0.28%（O3）**。
2. 在高度指针追踪的混合负载上，完整 9 轮（3 周期）QARMAv2-64 解密的端到端周期开销仅 **+5.43%（MinorCPU）** 和 **+3.50%（O3CPU）**——乱序执行通过指令级并行有效隐藏了近一半的 3 周期解密延迟。
3. 开启 `-mcrypdom-spill=all` 后几乎不增加额外开销（+0.06%），为后续 Phase 5/6/7 的全量评估奠定了极佳的性能基线。

---

## 4. 可复现验证命令

```bash
# 1. 编译 gem5.opt 与 FreeBSD /sbin/m5
make gem5 cross-m5

# 2. 运行 M9 裸机与 QEMU 逐比特差分门禁
bash tests/gem5/run_m9_gate.sh

# 3. 运行完整 M10 门禁（4 核 x 3 轮数 + 单调延迟 + FreeBSD 快照 + M8 54 项 + Minor/O3 金丝雀）
bash tests/gem5/run_m10_gate.sh
```
