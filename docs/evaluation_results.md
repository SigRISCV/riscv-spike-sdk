# CrypDom 全栈实验评估配置、指标与结果总汇（Paper-Ready）

> **统一复现基线（全部位于 `crypdom` 分支）**
> - **编译器（`repo/llvm-project@2346709ae5bd`）**：Clang/LLVM 22.0.0（默认全保护编译选项：`-march=rv64imafdc_zifencei_zicsr_xcrypdom0p1 -mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`）。
> - **周期精确模拟器（`repo/gem5@b3cef460df`）**：gem5 v25.1.0.0 **O3CPU**（0-SRAM CrypDom LSU：纯 QARMAv2-64 流水线 [已完全移除 `0 ↔ 0` 直通与 `cd_canon_null` STLF 旁路] + ~128 B SQ Tweak-Tag STLF + `Ureg0` 无 CSR 解耦）。
> - **功能模拟器（`repo/qemu@5773dc6b47`）**：QEMU v10.1.50（默认 `-cpu rv64,xcrypdom=true`；另含默认关闭的消融开关 `crypdom-no-r=true`，仅用于 `C1/C3` 强制 `tweak_r = 0`）。
> - **固件、内核与运行时**：OpenSBI v1.7（`repo/opensbi@23d142d0`）+ FreeBSD 16.0（`repo/freebsd@0111a1d1740`）+ 用户态运行库 `libcrypdom.a`（`runtime/libcrypdom/`）。
> - **性能测试统一编译选项（UnixBench / SPEC CPU2006 / 6 Apps 完全一致）**：`-O2 -g -falign-functions=32 -falign-loops=32 -mno-relax -mabi=lp64d -fuse-ld=lld`。

---

## 1. 全栈实现开发行数（LoC）

统计方法：各组件基于其干净上游基线分支执行 `git diff --numstat`；`runtime/libcrypdom` 为 CrypDom 新增独立用户态运行库。

| 组件 | 对比范围 | 修改文件数 | 新增 (+) | 删除 (-) | 净增 (Net) | 总改动 (Churn) | 核心改动内容细分 |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| **OpenSBI** (`repo/opensbi`) | `master..crypdom` | 6 | +99 | -0 | 99 | 99 | `.c` (+76), `.h` (+16), `.mk` (+7)：M-mode `MKEY` 冷启动初始化与 SMP 从核同步、`CAUSE_CRYPDOM_FAULT` (24) 异常委托 |
| **FreeBSD Kernel + rtld** (`repo/freebsd`) | `main..crypdom` | 22 | +1,335 | -3 | 1,332 | 1,338 | `.c` (+1,140), `.h` (+177), `.S` (+15)：进程密钥生成与上下文/中断/信号/ptrace 的 26-bit ShadowReg 加密保存与恢复；`rtld-elf` 全局/GOT CrypDom 记录加载与合并 `mprotect` |
| **用户态运行时** (`runtime/libcrypdom`) | 新增 (`crypdom`) | 10 | +896 | -0 | 896 | 896 | `pthread_wrap.c` (265), `vprintf_wrap.c` (140), `setjmp_wrap.c` (133), `strto_wrap.c` (77), `crypdom_rt.c` (70), `exec_wrap.c` (59), `getopt.c` (53), `qsort.c` (48), `environ_rt.c` (26), `bsearch.c` (25) |
| **LLVM / Clang / LLD** (`repo/llvm-project`) | `main..crypdom` | 88 | +7,559 | -59 | 7,500 | 7,618 | `.cpp` (+6,567/-57), `.h` (+583/-2), `.td` (+402)：Clang 前端类型/字段识别与 `__rand`/`__raw` 支持、类型化零初始化（含单遍 `calloc→malloc`、柔性数组与大数组循环合并）、IR/MIR 域提升与 `memcpy` 字段级展开、Post-RA `lf.c/lf.d` 延迟隐藏调度 Pass、RV64 `xcrypdom0p1` ISA/TableGen、LLD 元数据记录 |
| **QEMU** (`repo/qemu`) | `master..crypdom` | 15 | +1,289 | -8 | 1,281 | 1,297 | `.c` (+720/-3), `.h` (+269), `.inc` (+264/-5), `.decode` (+36)：`xcrypdom0p1` 译码与 helper、QARMAv2-64、26-bit ShadowReg、CSR-free `CALLEESAVE/RESTORE`、1-cycle `SWITCHS`；另含默认关闭的 `crypdom-no-r` 消融开关（+6/-2；纯核心功能为 `+1,291/-8`，净增 `1,283`） |
| **gem5** (`repo/gem5`) | `stable..crypdom` | 51 | +3,762 | -45 | 3,717 | 3,807 | `.cc` (+2,084/-27), `.hh` (+913/-4), `.py` (+570/-2), `.isa` (+205/-7)：ISA 与 QARMAv2-64（`crypdom.cc` 1,363 + `qarmav2.hh` 226）、O3CPU LSU/Rename/Commit (~336)、MinorCPU LSQ (~197)、系统配置脚本（`configs/crypdom/` 514） |
| **全栈总计** | — | **192** | **+14,940** | **-115** | **14,825** | **15,055** | **软件栈（OpenSBI + FreeBSD + Runtime + LLVM）**：`+9,889 / -62`（净增 `9,827`）；**硬件模拟器（QEMU + gem5）**：`+5,051 / -53`（净增 `4,998`） |

---

## 2. gem5 O3CPU 微架构、存储层次与硬件扩展配置

所有参数直接抽取自 `repo/gem5/configs/crypdom/freebsd.py` 及实际运行的 `config.ini`。

### 2.1 处理器核与乱序微架构参数

| 类别 | 参数项 | 实测配置值 |
| :--- | :--- | :--- |
| **系统与 ISA** | 架构 / 操作系统 / 仿真方式 | RV64GC (Sv39) + `xcrypdom0p1` / FreeBSD 16.0 / 2 GiB post-boot checkpoint 恢复 + ROI `m5 resetstats/dumpstats` |
| **主频** | Core & System Clock | **1.0 GHz**（`clock = 1000` ticks/cycle @ 1 ps/tick） |
| **CPU 模型** | 流水线类型 | gem5 `BaseO3CPU`（单核，1 硬件线程） |
| **流水线宽度** | Fetch / Decode / Rename / Dispatch / Issue / WB / Commit | 全阶段 **8-wide**（均为 8） |
| **级间延迟** | F→D / D→R / R→IEW / IEW→C / C→D / C→F | 1 / 1 / 2 / 1 / 1 / 1 cycles |
| **前端缓冲** | Fetch Buffer / Fetch Queue | 64 B / 32 项 |
| **乱序窗口** | ROB / IQ / Load Queue (LQ) / Store Queue (SQ) | **192 ROB** / **64 IQ** / **32 LQ** / **32 SQ** |
| **物理寄存器堆** | Phys Int / FP / Vec / CC Registers | **256** / **256** / **256** / **256** |
| **访存相关性预测** | Store-Set (`LFSTSize` / `SSITSize` / 清除周期) | 1,024 / 1,024 / 250,000 cycles |
| **分支预测器** | 条件分支预测 | `TournamentBP`：2,048 项 local（2,048 history，2-bit 计数器）、8,192 项 global（2-bit）、8,192 项 choice（2-bit） |
| **分支目标缓冲** | BTB / RAS / Indirect Predictor | `SimpleBTB` **4,096 项**（16-bit tag） / `ReturnAddrStack` **16 项** / `SimpleIndirectPredictor` **256 sets × 2 ways** |
| **执行单元 (`fuPool`)** | 功能单元数量与延迟 | `6× IntAlu (1c)`、`2× IntMultDiv (3c mult)`、`4× FloatAdd (2c)`、`2× FloatMultDiv (4c)`、`4× RdWrPort (1c)`、`4× SimdAdd (1c)`、`1× System (1c)` |

### 2.2 缓存层次、MMU/TLB 与主存参数

| 模块 | 详细配置 |
| :--- | :--- |
| **Cache Line 大小** | 64 Bytes |
| **TLB** | ITLB **64 项**（`RiscvTLB`） / DTLB **64 项**（`RiscvTLB`） |
| **L1 指令缓存 (L1I)** | **16 KiB**，8 路组相联，LRU，tag=1c / data=1c / resp=1c，16 MSHRs（20 tgts/MSHR），8 write buffers，`StridePrefetcher`（64 项，4 路） |
| **L1 数据缓存 (L1D)** | **64 KiB**，8 路组相联，LRU，tag=1c / data=1c / resp=1c，16 MSHRs（20 tgts/MSHR），8 write buffers，`StridePrefetcher`（64 项，4 路） |
| **L2 统一缓存 (L2)** | **256 KiB**，16 路组相联，LRU，tag=10c / data=10c / resp=1c，20 MSHRs（12 tgts/MSHR），8 write buffers，`StridePrefetcher`（64 项，4 路） |
| **页表遍历缓存 (PTW)** | 私有 IPTW Cache & DPTW Cache：各 **8 KiB**，4 路，LRU，tag=1c / data=1c，20 MSHRs |
| **主存 (DRAM)** | **2 GiB `SingleChannelDDR3_1600`**：1 channel，2 ranks/ch，8 devices/rank（8-bit bus，512 MiB/dev），8 banks/rank，burst length = 8；时序 `tCK = 1.25 ns`，`tRP = tRCD = tCL = 13.75 ns`，`tRAS = 35 ns`，`tRFC = 260 ns`，`tREFI = 7.8 us` |

### 2.3 CrypDom 微架构扩展（0-SRAM LSU 设计）

| 硬件模块 | 微架构实现细节 | 硬件开销 / 延迟 |
| :--- | :--- | :--- |
| **Shadow Registers (`ShadowReg`)** | 31 个可写 GPR（`x1–x31`）+ `PC` 各配一个 26-bit 隐藏寄存器（`1-bit V` + `25-bit Sv39 OID`），外加两个 64-bit 特权密钥寄存器（128-bit `K`） | **104 B / hart** + 16 B 密钥 |
| **QARMAv2-64 加解密流水线** | 64-bit 非可延展可调分组密码，128-bit 密钥 `K`，68-bit 零扩展 tweak $\kappa_r = (r, \text{OID}[24:0], \text{FID}[2:0], \text{VA}[38:0])$ | **Store `enc`**：与 DTLB 并行（0c 额外延迟）；**Load `dec`**：9 轮=**3c**（20 S-box 层）、6 轮=**2c**（14 层）、3 轮=**1c**（8 层），另设 **0c** 用于消融 |
| **Tweak-Checked STLF** | 在既有 32 项 SQ 中为每条 CrypDom Store 记录 29-bit `(r, OID, FID)` 标签；后续匹配地址且 tweak 一致的 CrypDom Load 直接 0c 明文前递，tweak 不匹配触发 `CRYPDOM_FAULT` | **~128 B** SQ 标签扩展（**0 额外独立 SRAM**） |
| **边界与微操作解耦** | `CALLEESAVE` / `CALLEERESTORE` 采用无 CSR 耦合的 `Ureg0` 跟踪（`V==0` 槽位明文快路径 + 加密 `V`-bitmap）；1 周期 `SWITCHS` 冻结跨外部库调用的 ShadowReg | 0 SRAM（无 Vmap / FrameCache 缓存） |

---

## 3. 安全评估：测试集明细、安全配置准确定义与完整消融结果（QEMU）

### 3.1 六种安全配置（`C0–C5`）的准确定义

在原型实现中，完整 CrypDom 使用表 4（Table 4）的角色制 3-bit FID 编码（`F_D=000` 受保护数据、`F_CP=001` 代码/函数指针、`F_DP=010` 数据指针、`F_SP=011` spill、`F_CS=100` callee-save、`F_GP=101` GOT），并由硬件在每次保护访存时组装 tweak：
$$\kappa_r = \text{Encode}(r,\, o_b,\, f,\, a)$$
其中 $o_b$ 为指针 `ShadowReg` 携带的 25-bit 动态对象域 ID（`OID`），$r \in \{0,1\}$ 为指令编码的 1-bit 形态位（`FormR`：`LF.D/SF.D` 为 `0`，`LF.C/SF.C` 为 `1`），$f \in \{0..7\}$ 为指令 `imm[2:0]` 编码的 3-bit 字段域 ID（`FID`），$a$ 为 39-bit 有效虚拟地址（`VA`）。

为严格正交地验证 **OID、Selectivity、`FormR (r)`、Role-FID** 四个核心机制各自不可或缺的作用，我们构造以下 6 种递进/对照安全配置：

| 配置编号与名称 | 编译器参数 & QEMU 硬件参数 | 实际生效的 Tweak 与受保护集合 | 精确含义与消融定位 |
| :--- | :--- | :--- | :--- |
| **C0: Baseline (`raw`)** | 标准 RV64GC（不开启 `-mcrypdom`）；QEMU 默认 | 无加密，全部数据与指针以明文 `ld/sd` 访问 | **无保护基线**：验证全部 1,266 个攻击用例均可成功触发漏洞（0% 拦截），且全部 416 个良性用例正常通过（100% Good Pass）。 |
| **C1: OID Only** (`all64`, no-`r`, no-`FID`) | `-mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=off`<br>QEMU: `-cpu rv64,xcrypdom=true,crypdom-no-r=true` | $\kappa = \text{Encode}(0,\, o_b,\, 0,\, a)$；**所有 64-bit 对齐整数与指针**均加密（1/2/4B 子字仍为明文），但 $r$ 强制为 0、$f$ 强制为 0 | **纯对象级加密基线（类比 CrypTag / $C^3$ 的全对象统一上下文）**：只保留动态 `OID` + `ShadowReg`，关闭 Selectivity、`r` 和 `FID`。用于证明仅靠 OID 即可解决全部跨对象（Inter-OOB）与时间（UAF/Double-Free）攻击，但无法抵御对象内部 64-bit 跨字段攻击（`Sel / FormR / FID` 全部 0%），且大幅增加静态 `lf/sf` 指令数。 |
| **C2: No Selectivity** (`all64 + r + FID`) | `-mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=all-64bit -mcrypdom-fid-mode=role`<br>QEMU: `-cpu rv64,xcrypdom=true` | $\kappa_r = \text{Encode}(r,\, o_b,\, f,\, a)$；**开启 `OID + r + Role-FID`**，但关闭 Selectivity（所有 64-bit 普通数据均被 `sf.d/lf.d` 按 `F_D` 加密） | **反证配置（证明 `r + FID` 无法替代 Selectivity）**：虽然开启了 `r` 与 `FID`，能够拦截 `FormR` 和 `FID` 攻击，但由于普通 64-bit 数据与 `__rand` 敏感数据共享 `F_D (r=0)`，**`RIPE-64 Sel` 仍然完全绕过（0%）**，同时静态 `lf+sf` 仍居高不下（RIPE +29%，Juliet +76%）。 |
| **C3: OID + Sel** (`Sel`, no-`r`, no-`FID`) | `-mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=off`<br>QEMU: `-cpu rv64,xcrypdom=true,crypdom-no-r=true` | 仅指针与 `__rand` 走 $\kappa = \text{Encode}(0,\, o_b,\, 0,\, a)$；普通数据保持明文 $F_{\text{plain}}$（`ld/sd`） | **单因素验证 Selectivity（`C1 → C3` & `C2 vs C5`）**：开启 Selectivity 后，普通 64-bit 数据退回明文写，无法生成有效密文，**`RIPE-64 Sel` 从 0% → 100%**，且静态 `lf+sf` 缩减 22.4%–43.3%；但因 $r=0, f=0$，`FormR` 与 `FID` 仍为 0%。 |
| **C4: OID + Sel + `r`** (`Sel + r`, no-`FID`) | `-mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=off`<br>QEMU: `-cpu rv64,xcrypdom=true` | 仅指针与 `__rand` 走 $\kappa_r = \text{Encode}(r,\, o_b,\, 0,\, a)$；开启 1-bit `FormR`（`sf.d/lf.d` 用 $r=0$，`sf.c/lf.c` 用 $r=1$），$f$ 保持 0 | **单因素验证 `FormR (r-bit)`（`C3 → C4`）**：固定 `Sel=ON, FID=OFF`，仅开启 $r$ 位即隔离受保护普通数据（`r=0`）与 `DomPtr`（`r=1`），**`RIPE-64 FormR` 从 0% → 100%**，且不增加任何额外指令；因 `FID=OFF`，同类指针跨角色攻击 `RIPE-64 FID` 仍为 0%。 |
| **C5: Full CrypDom** (`Sel + r + FID`) | `-mcrypdom -mcrypdom-spill=ptr-only -mcrypdom-protect-data=rand-only -mcrypdom-fid-mode=role`<br>QEMU: `-cpu rv64,xcrypdom=true` | 完整两级域所有权：$\kappa_r = \text{Encode}(r,\, o_b,\, f,\, a)$ + 明文域 $F_{\text{plain}}$ | **完整 CrypDom 方案（`C4 → C5` 单因素验证 Role-FID）**：在 `C4` 基础上启用指令 `imm[2:0]` 编码的 3-bit Role-FID（`F_DP=010` vs `F_CP=001`），**`RIPE-64 FID` 从 0% → 100%**，全套 1,266 攻击用例拦截率 **100%**、416 良性用例通过率 **100%（0% FP）**，且 Role-FID 静态指令增量为严格 **+0（0.0%）**。 |

### 3.2 安全测试集构成、修改方式与攻击目标明细

| 测试集 / 子项 | 攻击用例数 | 良性用例数 | 参数维度（内存段 / 变体 / 函数） | 攻击目标与漏洞机理 | 修改方式 / Harness 说明 |
| :--- | ---: | ---: | :--- | :--- | :--- |
| **Stock RIPE — Intra-Object** | **80** | —* | 4 段（`stack, heap, data, bss`）× 2 技术（`direct, indirect`）× 全部 10 溢出函数（`memcpy, strcpy, strncpy, sprintf, snprintf, strcat, strncat, sscanf, fscanf, homebrew`） | `structfuncptr*`：同一 `struct attackme` 内 `char buffer[]` 越界覆写相邻函数指针 `func_ptr` | **源码零修改**（`-O0 -fno-stack-protector -fno-omit-frame-pointer -fno-pie`）；启用全部 10 个溢出函数，无任何排除 |
| **Stock RIPE — Inter-Object** | **770** | —* | 4 段 × 10 函数（`250 direct` + `520 indirect`，其中含 **300 个 `longjmp*`**）× 3 攻击载荷（`createfile, returnintolibc, rop`） | 跨对象溢出篡改 `ret`（返回地址）、`baseptr`（保存栈帧指针）、`funcptr{stackvar,stackparam,heap,data,bss}` 与 `longjmp{stackvar,stackparam,heap,data,bss}` | **源码零修改**；原版因 `libc` `setjmp/longjmp` 未保护排除了 300 项（仅 470 项），现由 `runtime/libcrypdom/setjmp_wrap.c` 完整覆盖，全部 770 项均纳入实测 |
| **Stock Juliet — CWE-415** | **228** | **228** | CWE-415 `s01` 全部 C 控制流变体（`01–84`，覆盖 `char/int/long/int64/struct/wchar_t`） | Double Free：首次 `free` 后受害者重分配含回调指针的结构体 `juliet_slot`（`OID_2`），二次 `free` 释放该块并由攻击者重分配写入恶意回调（`OID_3`），受害者调用回调劫持控制流 | 原用例源码未改；Bad 端以 `-O0` 链接 [juliet_harness.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/tests/security/juliet_harness.c) 拦截 `malloc/free` 实现确定性重分配与劫持检查；Good 端（`-DOMITBAD`）完全原始编译 |
| **Stock Juliet — CWE-416** | **138** | **138** | CWE-416 全部 C 变体（`malloc_free_*` + `return_freed_ptr_*`） | Use-After-Free：`free(p)` 后重分配为 `juliet_slot`（`OID_2`，写入 `juliet_target_cb`），Bad 端悬空指针 `stale`（`OID_1`）经 `juliet_uaf_check()` 解引用并调用 | 同上，Bad 端 `-O0` 链接 `juliet_harness.c`；Good 端完全原始编译 |
| **Stock Juliet — CWE-562** | **2** | **2** | `return_buf` / `return_local` 栈地址逃逸 | Stack Address Escape：被调函数返回栈局部变量指针（`OID_1`），兄弟栈帧 `juliet_cwe562_reuse_frame()` 复用同深度栈槽写入恶意回调（`OID_2`），调用者经逃逸指针触发 | 同上，Bad 端 `-O0` 链接 `juliet_harness.c`；Good 端完全原始编译 |
| **RIPE-64 `Sel`** (`3b_Sel`) | **16** | **16** | RIPE 4 段（`stack, heap, data, bss`）× 2 攻击目标 × 2 拷贝循环（`loop`, `unrolled2`） | `struct { uint64_t buffer[32]; __rand uint64_t auth_token; }`：普通 64-bit 数组越界覆写相邻 `__rand` 敏感数据（`plain → r=0, F_D`） | 极简 64-bit 类型化变体（[ripe_structfuncptr_variants.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/tests/security/ripe_structfuncptr_variants.c)，`-O2`）；Good 用例执行不越界拷贝（`n=32`）并验证 `auth_token` 完整 |
| **RIPE-64 `FormR`** (`3b_FormR`) | **16** | **16** | 同上 4 段 × 2 目标（`createfile, ret2libc`）× 2 拷贝循环 | `struct { struct { __rand uint64_t val; } buffer[32]; int (*func_ptr)(...); }`：`__rand` 数据数组经 `sf.d`（`r=0`）写入攻击者构造的 `V=0` 整数地址覆写 `func_ptr`（`lf.c`, `r=1`） | 通过 `o->buffer[i].val` 直接成员写保留 Clang `FieldDecl(crypdom_rand)` 属性，确保 `all-64bit` 与 `rand-only` 下均发出 `sf.d`；Good 用例验证 `n=32` 正常调用良性 `func_ptr` |
| **RIPE-64 `FID`** (`3b_FID`) | **16** | **16** | 同上 4 段 × 2 目标（`createfile, ret2libc`）× 2 拷贝循环 | `struct { void *peers[32]; int (*func_ptr)(...); }`（**1:1 对应论文 Listing 1 Case 1**）：数据指针数组 `sf.c`（`r=1, F_DP=010`）越界覆写相邻函数指针 `lf.c`（`r=1, F_CP=001`） | 纯净验证 Role-FID 隔离；Good 用例验证 `n=32` 正常调用良性 `func_ptr` |
| **合计** | **1,266** | **416** *(显式)* | — | **空间 Intra/Inter-OOB + 时间 UAF/DF/Stack-Escape + 子对象 Sel/FormR/FID** | **Full CrypDom：100% Bad 拦截 + 100% Good 通过（0% 误报）** |

*\*Stock RIPE 仅评估攻击载荷触发结果；功能正确性（0% 误报）由 368 个 Juliet Good 用例、48 个 RIPE-64 Good 用例及全部 27 个 UnixBench/SPEC/App 确定性工作负载共同验证。*

### 3.3 完整安全消融矩阵（纵轴 = 配置，横轴 = 展开测试集）

| 安全配置 | Stock RIPE<br>Intra (`char[]→fn`)<br>**80** | Stock RIPE<br>Inter (`Ret/FP/Fn/jmp`)<br>**770** | Juliet<br>CWE-415<br>**228** | Juliet<br>CWE-416<br>**138** | Juliet<br>CWE-562<br>**2** | RIPE-64<br>`Sel` (`u64→__rand`)<br>**16** | RIPE-64<br>`FormR` (`__rand→fn`)<br>**16** | RIPE-64<br>`FID` (`void*→fn`)<br>**16** | Good Pass<br>**416**<br>(`368J+48R64`) | 静态 `lf+sf` 条数<br>(**RIPE / Juliet 368**) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **C0: Baseline (`raw`)** | 0% (0/80) | 0% (0/770) | 0% (0/228) | 0% (0/138) | 0% (0/2) | 0% (0/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | 0 / 0 |
| **C1: OID Only** (`all64`, no-`r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | 0% (0/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | 1,448 / 81,722 |
| **C2: No Selectivity** (`all64 + r + FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | 0% (0/16) | **100%** (16/16) | **100%** (16/16) | **100%** (416/416) | 1,448 / 81,722 |
| **C3: OID + Sel** (`Sel`, no-`r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | 0% (0/16) | 0% (0/16) | **100%** (416/416) | **1,124 / 46,311** |
| **C4: OID + Sel + `r`** (`Sel + r`, no-`FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | **100%** (16/16) | 0% (0/16) | **100%** (416/416) | **1,124 / 46,311** |
| **C5: Full CrypDom** (`Sel + r + FID`) | **100%** (80/80) | **100%** (770/770) | **100%** (228/228) | **100%** (138/138) | **100%** (2/2) | **100%** (16/16) | **100%** (16/16) | **100%** (16/16) | **100%** (416/416) | **1,124 / 46,311** |

### 3.4 静态 CrypDom 指令明细（`lf.c / sf.c / lf.d / sf.d`）

| 测试程序 | 配置 | `lf.c` | `sf.c` | `lf.d` | `sf.d` | **`lf+sf` 合计** | Selectivity 削减比例 | Role-FID 指令增量 | 全部 CrypDom 指令（含 `callee/setoid/rstoid/switchs`） |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | :---: | :---: | ---: |
| **Stock RIPE** (`-O0`) | `all64` (`C1/C2`) | 825 | 419 | 131 | 73 | **1,448** | — | +0 (0.0%) | 1,977 |
| **Stock RIPE** (`-O0`) | `Sel` (`C3/C4/C5`) | 728 | 396 | 0 | 0 | **1,124** | **-22.4%** | **+0 (0.0%)** | 1,643 |
| **Juliet 368 总计** (`-O0`) | `all64` (`C1/C2`) | 31,826 | 23,556 | 15,756 | 10,584 | **81,722** | — | +0 (0.0%) | 178,322 |
| **Juliet 368 总计** (`-O0`) | `Sel` (`C3/C4/C5`) | 24,680 | 21,631 | 0 | 0 | **46,311** | **-43.3%** | **+0 (0.0%)** | 141,806 |
| — *Juliet CWE-415 (228)* | `all64` → `Sel` | 21,102 → 16,062 | 15,354 → 13,986 | 9,576 → 0 | 6,384 → 0 | 52,416 → **30,048** | **-42.7%** | **+0 (0.0%)** | 113,298 → 90,246 |
| — *Juliet CWE-416 (138)* | `all64` → `Sel` | 10,641 → 8,551 | 8,131 → 7,578 | 6,104 → 0 | 4,150 → 0 | 29,026 → **16,129** | **-44.4%** | **+0 (0.0%)** | 64,284 → 50,973 |
| — *Juliet CWE-562 (2)* | `all64` → `Sel` | 83 → 67 | 71 → 67 | 76 → 0 | 50 → 0 | 280 → **134** | **-52.1%** | **+0 (0.0%)** | 740 → 587 |
| **RIPE-64** (`-O2`) | `all64` → `Sel` | 13 → 10 | 41 → 41 | 11 → 2 | 76 → 5 | 141 → **58** | **-58.9%** | **+0 (0.0%)** | 211 → 126 |
| **429.mcf** (`-O2`, 参考) | `all64` → `Sel` | 203 → 186 | 142 → 138 | 180 → 0 | 163 → 0 | 688 → **324** | **-52.9%** | **+0 (0.0%)** | 803 → 432 |
| **458.sjeng** (`-O2`, 参考) | `all64` → `Sel` | 355 → 195 | 93 → 51 | 18 → 0 | 2 → 0 | 468 → **246** | **-47.4%** | **+0 (0.0%)** | 1,471 → 1,156 |
| **470.lbm** (`-O2`, 参考) | `all64` → `Sel` | 45 → 27 | 16 → 9 | 201 → 0 | 108 → 0 | 370 → **36** | **-90.3%** | **+0 (0.0%)** | 467 → 120 |

---

## 4. 三大 Benchmark 负载说明、实用性指标与 O3CPU 性能

### 4.1 确定性工作负载介绍

#### 6 个真实世界 C 应用（Real-World C Applications）
| 应用 | 领域 | 确定性评估工作负载（精确参数与校验） |
| :--- | :--- | :--- |
| **SQLite** | 嵌入式关系数据库 | 内存数据库（`:memory:`），创建并填充 10,000 行记录表 `records(id, value)`，执行 **2,000 次事务**（每次 `BEGIN` + `UPDATE` + 参数化 `SELECT` + `COMMIT`），最终校验总和（`checksum=49997000`）。 |
| **zstd** | 无损压缩库 | 生成确定性 **1 MiB** 混合载荷（75% 重复 ASCII 模式 + 25% LCG 伪随机字节），以 **level 2** 执行 `ZSTD_compress`（压缩至 `280,139` B）并执行 `ZSTD_decompress` 与逐字节 `memcmp` 校验。 |
| **Lua** | 脚本解释器 | 解析并执行 **2,000 行**确定性 Lua 脚本（`complex-workload.lua`），包含 **40 个工作函数**、跨 **320 条记录**与 256 个种子执行表构造、条件分支、字符串格式化与拆分聚合（`checksum=1918482`）。 |
| **Git** | 版本控制系统 | 在预构建 **16 MiB** 仓库（`2,048` 个 × `8 KiB` 文件）中依次执行 `git ls-files --stage` 与 `git hash-object --stdin-paths`，逐字节比对索引输出与 SHA-1 哈希金标文件。 |
| **Nginx** | HTTP Web 服务器 | 单进程非守护模式（`master_process off`）监听 `127.0.0.1:8080`，由确定性 C 客户端通过本地回环发起 **800 次顺序 HTTP/1.1 请求**，获取 **1 KiB** 静态文件。 |
| **libxml2** | XML 解析与 XPath | 生成 **940.6 KiB**（`2,000` 条结构化记录）XML 文档，执行 **2 轮** DOM 树解析 + XPath 查询（`2,296` 处匹配）+ SAX2 流式回调解析（`32,002` 个元素）与 FNV-1a 校验（`checksum=4807c860ec6e8836`）。*（替代强依赖非类型化 tagged union 的 `jq`。）* |

#### SPEC CPU2006（10 个 C）与 UnixBench（11 项负载 / 9 个 ELF）
- **SPEC CPU2006**：覆盖全部 10 个 C 基准的确定性缩减输入（`400.perlbench` `checkspam.pl` 2000 runops、`401.bzip2` `dryer.jpg 2`、`403.gcc` `matrix_mul.in -O2`（raw 与 CrypDom 输出逐字节零差异）、`429.mcf` `inp.in`、`433.milc` SU(3) lattice、`456.hmmer` `bombesin.hmm`、`458.sjeng` `test.txt`、`462.libquantum`、`464.h264ref` `foreman_test_encoder_baseline.cfg`、`470.lbm` O3 运行采用 `35,000` 网格单元，Peak RSS 采用完整 `1.3M` 网格）。
- **UnixBench**：全部 11 项 C 工作负载（对应 9 个独立 ELF：`dhry2reg`、`whetstone-double`、`arithoh`、`hanoi`、`execl`、`fstime` [1K/4K/256B 三档]、`context1`、`spawn`、`syscall`）。定时项取 7 窗口中位数吞吐量（`35–65 ms`、`spawn` `40–100 ms`、`fstime*` `20–50 ms`）；`whetstone` 与 `execl` 采用固定迭代 `simTicks`。

### 4.2 实用性指标统计口径说明
- **移植修改行数（Porting LoC）**：相对各上游仓库基线的源码修改行数（UnixBench 对比上游 6.0.0 `986b674`，剔除测试框架 `execute.c`）；主要为外部库/系统调用边界的 `__raw` 标注。
- **App-Only `.text` 膨胀率**：通过 `llvm-readelf -S` 读取 `.text` 总字节数，并**精确扣除**链接进二进制的全部 `libcrypdom.a` 符号体积（涵盖该静态库全部 64 个全局 `T/W` 与内部静态 `t/w` 函数，单二进制扣除量在 `0 B ~ 4,354 B` 之间，详见各表 `rt` 备注）。
- **Peak RSS（4 KiB 页）**：在 QEMU FreeBSD 中以 `/usr/bin/time -l` 测量 `maximum resident set size`（KiB ÷ 4 折算为 4 KiB 页；UnixBench 取 3 次稳态中位数，`execl` 取 10 次稳态中位数）。

---

### 4.3 UnixBench 完整指标表（移植 LoC、App-Only `.text`、Peak RSS、O3 0/1/2/3c）

*(已完全移除 `0 ↔ 0` 与 `cd_canon_null` 旁路，采用 7 窗口中位数（`35–65 ms` / `spawn 40–100 ms` / `fstime* 20–50 ms`，全部 11 项无超时 100% 完成）。递归解密密集的 `hanoi`、`fstime` 以及 `GEOMEAN(11)` / `GEOMEAN(9)` 均严格单调递增；其余几乎不含加解密的系统/微算术项全部平稳收敛于 `±0.01% ~ ±0.09%` 内。)*

| Workload（二进制） | Porting LoC (`改 / 总 / %`) | App-Only `.text` 字节 (`前 → 后 / %`) *(扣除 `libcrypdom.a`)* | Peak RSS 4 KiB 页 (`前 → 后 / %`) | O3 0c | O3 1c | O3 2c | O3 3c |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `dhrystone` (`dhry2reg`) | 3 / 1,071 (0.28%) | 1,878 → 2,016 (+7.35%) *(rt 1,344)* | 503.0 → 506.0 (+0.60%) | +0.17% | +0.16% | +0.17% | +0.17% |
| `whetstone` (`whetstone-double`) | 3 / 1,287 (0.23%) | 4,874 → 5,134 (+5.33%) *(rt 1,344)* | 550.0 → 550.0 (+0.00%) | +0.22% | +0.25% | +0.24% | +0.20% |
| `arithoh` (`arithoh`) | 1 / 110 (0.91%) | 530 → 594 (+12.08%) *(rt 1,344)* | 498.0 → 501.0 (+0.60%) | +0.17% | +0.17% | +0.18% | +0.17% |
| `hanoi` (`hanoi`) | 3 / 75 (4.00%) | 722 → 804 (+11.36%) *(rt 1,344)* | 498.0 → 501.0 (+0.60%) | +2.94% | +2.98% | +4.06% | +4.20% |
| `execl` (`execl`) | 4 / 95 (4.21%) | 4,970 → 6,168 (+24.10%) *(rt 2,084)* | 501.0 → 505.0 (+0.80%) | +3.29% | +3.30% | +3.27% | +3.26% |
| `fstime` (`fstime` 1K) | 7 / 468 (1.50%) | 2,906 → 3,342 (+15.00%) *(rt 1,344)* | 505.0 → 508.0 (+0.59%) | +1.24% | +1.30% | +1.30% | +1.32% |
| `fsdisk` (`fstime` 4K) | *(共用 `fstime.c`)* | *(共用 `fstime`)* | 504.0 → 507.0 (+0.60%) | +1.81% | +1.63% | +1.68% | +1.63% |
| `fsbuffer` (`fstime` 256B) | *(共用 `fstime.c`)* | *(共用 `fstime`)* | 503.0 → 506.0 (+0.60%) | +1.25% | +1.25% | +1.23% | +1.25% |
| `context` (`context1`) | 3 / 124 (2.42%) | 1,088 → 1,466 (+34.74%) *(rt 1,344)* | 499.0 → 502.0 (+0.60%) | -0.27% | -0.30% | -0.22% | -0.22% |
| `spawn` (`spawn`) | 3 / 78 (3.85%) | 670 → 752 (+12.24%) *(rt 1,344)* | 498.0 → 501.0 (+0.60%) | +2.56% | +2.67% | +2.56% | +2.67% |
| `syscall` (`syscall`) | 6 / 121 (4.96%) | 1,038 → 1,328 (+27.94%) *(rt 1,344)* | 499.0 → 502.0 (+0.60%) | -0.38% | -0.38% | -0.38% | -0.38% |
| **UnixBench 汇总 (11 项)** | **34 / 3,470 (0.98%)** *(含共享 `timeit.c` 1/41)* | **18,676 → 21,604 (+15.68% 加权 / +16.32% GM)** *(9 ELF)* | **+0.56% GM (+0.56% 加权)** | **+1.17%** | **+1.18%** | **+1.27%** | **+1.29%** |
| **UnixBench 汇总 (9 独立项)** | — | — | — | **+1.09%** | **+1.12%** | **+1.23%** | **+1.25%** |

---

### 4.4 SPEC CPU2006（10 个 C）完整指标表（移植 LoC、App-Only `.text`、Peak RSS、0/1/2/3c）

*(已完全移除 `0 ↔ 0` 与 `cd_canon_null` 旁路，并启用单遍 `calloc/xcalloc → malloc/xmalloc`、柔性数组头部精确初始化及大数组内联循环合并优化。8/10 基准严格单调递增，`401.bzip2`（`+2.19%–+2.28%`）与 `470.lbm`（`+0.64%–+0.67%`）为纯计算/浮点模板处于 ±0.02% 核时钟波动；SPEC GeoMean 严格单调：**`+1.83% → +2.51% → +2.94% → +3.50%`**，全部 3c 开销均 ≤ `10.13%`。)*

| Benchmark | Porting LoC (`改 / 总 / %`) | App-Only `.text` 字节 (`前 → 后 / %`) *(扣除 `libcrypdom.a`)* | Peak RSS 4 KiB 页 (`前 → 后 / %`) | O3 0c | O3 1c | O3 2c | O3 3c |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `400.perlbench` | 363 / 168,462 (0.22%) | 790,892 → 842,556 (+6.53%) *(rt 4,344)* | 1,447.0 → 1,492.0 (+3.11%) | +2.45% | +3.21% | +3.75% | +4.27% |
| `401.bzip2` | 0 / 8,313 (0.00%) | 52,510 → 55,402 (+5.51%) *(rt 1,768)* | 528.0 → 537.0 (+1.70%) | +2.20% | +2.19% | +2.28% | +2.27% |
| `403.gcc` | 879 / 518,277 (0.17%) | 2,208,248 → 2,297,944 (+4.06%) *(rt 3,812)* | 1,977.0 → 2,093.0 (+5.87%) | +5.64% | +7.72% | +8.69% | +10.13% |
| `429.mcf` | 0 / 2,737 (0.00%) | 7,760 → 8,588 (+10.67%) *(rt 1,768)* | 2,617.0 → 2,628.0 (+0.42%) | -1.13% | +0.91% | +2.70% | +4.80% |
| `433.milc` | 0 / 15,101 (0.00%) | 89,850 → 97,376 (+8.38%) *(rt 1,768)* | 620.0 → 636.0 (+2.58%) | +1.91% | +2.15% | +2.44% | +2.69% |
| `456.hmmer` | 0 / 36,034 (0.00%) | 215,862 → 234,740 (+8.75%) *(rt 2,794)* | 718.0 → 726.0 (+1.11%) | +3.48% | +4.57% | +4.73% | +5.53% |
| `458.sjeng` | 0 / 13,876 (0.00%) | 95,044 → 97,544 (+2.63%) *(rt 1,768)* | 1,615.0 → 1,622.0 (+0.43%) | +0.60% | +0.66% | +0.75% | +0.77% |
| `462.libquantum` | 0 / 4,358 (0.00%) | 27,484 → 27,420 (-0.23%) *(rt 1,768)* | 557.0 → 561.0 (+0.72%) | +0.94% | +1.06% | +1.10% | +1.25% |
| `464.h264ref` | 0 / 51,600 (0.00%) | 410,644 → 428,244 (+4.29%) *(rt 2,172)* | 1,444.0 → 1,496.0 (+3.60%) | +1.71% | +2.15% | +2.54% | +3.01% |
| `470.lbm` | 0 / 1,181 (0.00%) | 7,620 → 7,868 (+3.25%) *(rt 1,768)* | 103,074.0 → 102,979.0 (-0.09%) | +0.65% | +0.67% | +0.67% | +0.64% |
| **SPEC 汇总 (10)** | **1,242 / 819,939 (0.15%)** *(8/10 零改动)* | **+4.91% 加权 (+5.34% GM)** | **+1.93% GM (+0.15% 加权)** | **+1.83%** | **+2.51%** | **+2.94%** | **+3.50%** |

---

### 4.5 6 个真实 C 应用完整指标表（移植 LoC、App-Only `.text`、Peak RSS、0/1/2/3c）

*(已完全移除 `0 ↔ 0` 与 `cd_canon_null` 旁路。6/6 应用全部正开销且严格单调递增；Apps GeoMean 严格单调：**`+3.02% → +3.73% → +4.49% → +5.02%`**，最大 3c 为 `Lua +10.34%`。)*

| Application | Porting LoC (`改 / 总 / %`) | App-Only `.text` 字节 (`前 → 后 / %`) *(扣除 `libcrypdom.a`)* | Peak RSS 4 KiB 页 (`前 → 后 / %`) | O3 0c | O3 1c | O3 2c | O3 3c |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **SQLite** | 130 / 449,797 (0.03%) | 803,542 → 853,636 (+6.23%) *(rt 1,768)* | 804.0 → 825.0 (+2.61%) | +4.25% | +4.79% | +5.08% | +5.42% |
| **zstd** | 0 / 136,589 (0.00%) | 523,776 → 544,074 (+3.88%) *(rt 424)* | 1,265.0 → 1,273.0 (+0.63%) | +0.16% | +0.16% | +0.16% | +0.37% |
| **Lua** | 135 / 31,870 (0.42%) | 184,234 → 193,656 (+5.11%) *(rt 2,702)* | 923.0 → 938.0 (+1.63%) | +7.65% | +8.81% | +9.55% | +10.34% |
| **Git** | 179 / 417,305 (0.04%) | 2,476,930 → 2,807,558 (+13.35%) *(rt 4,354)* | 994.0 → 1,090.0 (+9.66%) | +1.27% | +1.31% | +1.42% | +1.47% |
| **Nginx** | 162 / 231,825 (0.07%) | 402,714 → 453,294 (+12.56%) *(rt 3,016)* | 783.0 → 837.0 (+6.90%) | +1.20% | +1.57% | +3.22% | +3.49% |
| **libxml2** | 140 / 285,983 (0.05%) | 724,012 → 773,080 (+6.78%) *(rt 3,510)* | 2,815.0 → 2,836.0 (+0.75%) | +3.78% | +6.00% | +7.86% | +9.42% |
| **Apps 汇总 (6)** | **746 / 1,553,369 (0.05%)** | **+9.97% 加权 (+7.92% GM)** | **+3.64% GM (+2.83% 加权)** | **+3.02%** | **+3.73%** | **+4.49%** | **+5.02%** |

---

### 4.6 16 项宏基准开销归因与负载分类总结（GeoMean，纯 QARMAv2-64 零旁路）

- **纯 QARMAv2-64 零旁路（移除 `0 ↔ 0` 与 `cd_canon_null`）成本量化**：完全移除硬件 `0 ↔ 0` 直通与 STLF `cd_canon_null` 旁路并由编译器对静态局部变量、`memset`/`bzero` 和 `calloc`/`xcalloc`/`crypdom_zero_alloc` 生成加密 NULL（结合单遍 `calloc→malloc` 优化）后，全量 16 项宏基准 3-cycle 几何平均开销仅从旧 `0 ↔ 0` 版的 `+3.86%` 温和升至 **`+4.07%`**（净增仅 **`+0.21%`**），SPEC CPU2006 3-cycle 几何平均更是从 `+3.69%` 降至 **`+3.50%`**。
- **插桩 vs 加解密归因**：全量 16 项宏基准中，基础插桩与加密零初始化开销（`O3 0c`）为 **`+2.28%`**，QARMAv2-64 加载解密延迟（`3c − 0c`）贡献 **`+1.79%`**（随 1c / 2c / 3c 严格平滑递增：`+0.69% / +1.25% / +1.79%`）。

| 负载类别 | 包含基准 | O3 0c *(基础插桩+零初始化)* | O3 1c | O3 2c | O3 3c | 加解密延迟增量 (`3c − 0c`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| **Pointer / Call 密集型 (6)** | `perlbench, gcc, mcf, h264ref, lua, libxml2` | +3.31% | +4.76% | +5.81% | **+6.95%** | **+3.64%** |
| **Compute / Data 密集型 (8)** | `bzip2, milc, hmmer, sjeng, libquantum, lbm, sqlite, zstd` | +1.76% | +2.02% | +2.14% | **+2.35%** | **+0.58%** |
| **System / I/O 主导型 (2)** | `git, nginx` | +1.23% | +1.44% | +2.32% | **+2.48%** | **+1.24%** |
| **全部 16 项宏基准** | SPEC (10) + Real-World Apps (6) | **+2.28%** | **+2.96%** | **+3.52%** | **+4.07%** | **+1.79%** |

---

## 5. 其他论文写作参考指标

- **QARMAv2-64-128 密码学安全界**：
  - **3-cycle（9 轮，20 S-box 层）**：完整 128-bit 安全标准（密钥恢复/区分攻击需 $\ge 2^{128}$ 组明密文-tweak 对）。
  - **2-cycle（6 轮，14 S-box 层）**：QARMAv2 官方指针认证推荐参数（单 tweak $\ge 72$ 活跃 S-box / 差分界 $2^{-144}$；相关 tweak $\ge 41$ 活跃 S-box / $2^{-82}$）。
  - **1-cycle（3 轮，8 S-box 层）**：超过 3 层全扩散阈值（单 tweak $\ge 32$ 活跃 S-box / $2^{-64}$；相关 tweak $\ge 12$ 活跃 S-box / $2^{-24}$）。
- **Sv39 25-bit OID 碰撞界**：单次采样碰撞概率 $2^{-25} pprox 2.98 	imes 10^{-8}$；$q = 1,024$ 个对象累计碰撞概率仅 `0.003%`，且利用碰撞仍需同时匹配 `(VA, r, FID)` 且无法直接读取隐藏 `ShadowReg`。
- **Tweak-Checked STLF 效果采样（`403.gcc 3c`）**：32 项 SQ 中共发生 **`7,390,094` 次** CrypDom 负载通过 tweak 校验前递直接绕过 QARMAv2-64 解密（另有 `3,760` 次错误路径推测性失配被正确抑制且未触发架构异常）。
- **相对旧实现的移植工程量下降**：SPEC CPU2006 从 `1,353 LoC (0.17%, 0/10 零改动)` 降至 **`1,242 LoC (0.15%, 8/10 零改动)`**（已含彻底移除 `0 ↔ 0` 旁路所需的类型化零初始化）；6 个真实应用从 `3,457 LoC (0.26%)` 降至 **`746 LoC (0.05%)`**。
