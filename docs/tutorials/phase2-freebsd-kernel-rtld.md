# Phase 2 技术教程：FreeBSD 16.0 CrypDom 内核、信号帧认证与 U-mode 两级域加载器

本文档总结 **Phase 2（M4 + M5）** 在 FreeBSD 16.0 内核、OpenSBI SMP 密钥分发、`rtld-elf` 动态加载器及 GDB 调试器上的重构设计，对比旧版 `SigRISCV` 实现的核心痛点、引入的新思想与工程实践，以及在 SMP 与密码学验收中捕获并修复的典型问题。

---

## 1. 新旧架构全景对比

| 维度 | 旧版 `SigRISCV` 实现 | 新版 `CrypDom` 实现（Phase 2） | 核心收益 |
| :--- | :--- | :--- | :--- |
| **线程/进程上下文存储** | `gpr_id[32]` 直接挂在 `struct proc` 上（所有线程共享一份 ShadowReg 槽位） | `p_crypdom_skey_enc[2]` 与 `p_crypdom_enabled` 挂在 `struct proc`；`pcb_crypdom_ctx_enc[23]` 与 `pcb_crypdom_scratch` 挂在每线程 `struct pcb` | **原生支持多线程（`pthread`）与多核 SMP**；消除跨线程上下文互相踩踏 |
| **内核态密钥与上下文保密** | 上下文/密钥部分明文或弱耦合存放 | 所有进程 `SKEY`、线程 `ShadowReg` 与 `PRNG` 状态在内核内存中始终通过 S-mode `sf.d`/`lf.d` 用硬件 `MKEY` 加密存储 | 即使内核内存泄露，攻击者也无法获取进程 `SKEY` 或用户态 `OID` |
| **SMP `MKEY` 初始化** | 单核启动初始化 | OpenSBI 冷启动由 Hart 0 生成系统级 128-bit `MKEY` 存入 M-mode PMP 独占 RAM（`S/U: ()`），次级 Hart 热启动加载同一 `MKEY` | 多核线程迁移（Hart 0 保存 → Hart 1 恢复）加解密完全一致 |
| **`fork()` / `pthread` PRNG** | 子进程继承父进程 PRNG 状态 | `crypdom_fork()` 与 `crypdom_copy_thread()` 均调用 `crypdom_seed_prng_words()` 重新播种 | 父子进程、兄弟线程绝不采样相关联的 OID 序列 |
| **信号处理与防篡改** | 依赖自定义硬件状态或缺少完整信号帧认证 | 扩展 `struct sigframe` 增加 `sf_crypdom_enc[20]`；内核用 `MKEY` 做 **CBC 加密（`fid=0`）+ 域分离 QARMAv2 CBC-MAC（`fid=1`）** 绑定 `(ucontext_va, pid)`；篡改任意 1 bit 在 `sys_sigreturn` 立即触发 `SIGSEGV` | **0 字节额外硬件成本**解决信号回调（包括在 `SWITCHS` `EN=0` 外部调用期间触发信号并切回 `EN=1` 执行信号处理函数） |
| **ELF 元数据与 `rtld-elf`** | 10+ 张分散 `.sig_*` 节表，动态链接器需要特殊机制获取 OID | 统一 `PT_RISCV_CRYPDOM (0x70000010)` + `AT_CRYPDOM_HEADER (40)` + 48B `crypdom_header_t` + 24B `crypdom_init_record_t[]`；**100% U-mode `oid_pool` 三阶段加载** | 零特权 CSR 泄露；PIE 安全；一套统一循环覆盖全局对象、`.rodata`、`.got` 和 TLS |
| **系统头文件 `__raw` 标注** | 手动修改 42 个 FreeBSD 系统头文件（~1,400 行侵入式 diff） | `<sys/cdefs.h>` 提供非 CrypDom 模式空宏 `#define __raw` / `#define __rand`；Phase 3 编译器通过 `SourceManager::isInSystemHeader()` 自动识别系统头文件外部边界 | **0 行侵入式系统头文件修改**，自动覆盖全部 100+ 系统与第三方库头文件 |
| **调试器支持** | 缺少标准 `ptrace` regset | FreeBSD `ELF_REGSET(NT_RISCV_CRYPDOM = 0x902)` + GDB `riscv-fbsd-tdep`/`riscv-fbsd-nat`/`riscv-tdep` 内联打印 `[V=.. OID=..]` | 原生支持 `ptrace(PT_GETREGSET/SETREGSET)`、core dump note 与 GDB `info registers` |

---

## 2. 关键新思想与技术拆解

### 2.1 SMP 安全的上下文切换顺序（`swtch.S` + `critical_enter`）

在 FreeBSD `SCHED_ULE + SMP` 调度器中，`cpu_switch(old, new, mtx)` 释放 `old` 线程锁（`sd s2, TD_LOCK(s0)`）的瞬间，另一个核心即可立即调度运行 `old`。因此 `swtch.S` 中严格遵守如下原子顺序：

1. **释放 `old` 之前**：调用 `crypdom_save_sw(old)`，将硬件 31 个 `GPR_SR`、`PC_SR`、`CDCSR`、`CD_EXIT_PC` 和 4×64-bit `CD_PRNG` 用 `MKEY` 加密写入 `old->td_pcb->pcb_crypdom_ctx_enc`；
2. 切换页表 `pmap_activate_sw(new)` 并释放 `old` 线程锁；
3. **等待 `new` 的 `blocked_lock` 自旋结束之后**（确保前一个核心已完成 `new` 的 `crypdom_save_sw`）：调用 `crypdom_activate_sw(new)`，解密并装载 `new->td_proc->p_crypdom_skey_enc` 与 `new->td_pcb->pcb_crypdom_ctx_enc`。

同时，在所有非调度上下文的 C 接口（`crypdom_exec_init`、`crypdom_fork`、`crypdom_sendsig`、`crypdom_sigreturn`、`crypdom_get_regset` 等）中均使用 `critical_enter()` / `critical_exit()` 禁止抢占，防止读/写 32 个硬件 CSR 的中途被时钟中断切走。

### 2.2 域分离的信号帧加密与 CBC-MAC 认证（一个经典的密码学教训）

为了防止用户态恶意代码在信号处理函数中篡改栈上保存的 `ShadowReg` / `CDCSR` / `CD_EXIT_PC`，内核 `sendsig` 在 `struct sigframe` 末尾附加了 20 个 64-bit 字 `sf_crypdom_enc[20]`（19 个密文字 + 1 个 64-bit MAC 标签），并用 `iv = CRYPDOM_SIG_MAGIC ^ uc_uaddr ^ ((uint64_t)pid << 32)` 绑定栈帧虚拟地址与进程 PID。

**在 M4 验收（T5 篡改测试）中，我们捕获了一个极具教学意义的密码学陷阱**：
- **错误初版**：用同一把加密函数 $E_{K,\text{fid}=0}$ 与相同初始值 `prev = mac = iv` 同时做 CBC 加密与 CBC-MAC：
  - $C_i = E_0(P_i \oplus C_{i-1})$，而 $M_i = E_0(P_i \oplus M_{i-1})$。
  - 由数学归纳法立即得出 $M_i \equiv C_i$！于是当攻击者篡改 $C_0$ 时，解密端算出 $P'_0 = D_0(C'_0) \oplus \text{iv}$，随后重算 MAC 得到 $M'_0 = E_0(\text{iv} \oplus D_0(C'_0) \oplus \text{iv}) = C'_0$，下一轮 $C'_0$ 又被 $P'_1 = D_0(C_1) \oplus C'_0$ 精确抵消，最终 $M'_{18} \equiv C_{18} = \text{tag}$，**篡改 $C_0..C_{17}$ 竟能 100% 绕过校验！**
- **修复后的域分离方案**：充分利用 CrypDom 硬件 `sf.d` 指令自带的 3-bit `fid` tweak 域分离能力：
  - 加密流使用 **`fid = 0`**（`.insn s 0x0b, 2, %0, 0(%1)`），初始值 `prev = iv`；
  - 认证 CBC-MAC 使用 **`fid = 1`**（`.insn s 0x0b, 2, %0, 1(%1)`），初始值 `mac = ~iv`！
  - 两个 QARMAv2-64 tweak 相互独立，任何 1 bit 翻转在 `sf_crypdom_enc[0..19]`、栈地址或 PID 上都会以 $1 - 2^{-64}$ 的概率触发 MAC 校验失败，内核随即调用 `sigexit(td, SIGSEGV)` 立即终止进程。

### 2.3 U-mode 零特权 CSR 泄露的 `rtld-elf` 两级域加载器

在 CrypDom 论文中，动态链接器 `rtld-elf` 运行在 U-mode，无法也不能读写特权 `CD_GPR_SR*` CSR。我们利用 ISA 自身的传播代数实现了纯 U-mode 的任意域合成：

1. **利用 `SETOID rd, x0` 构造“零偏移 OID 令牌”**：
   - `SETOID ztag, x0` 生成 `(GPR = 0, V = 1, OID != 0)`，存入 `oid_pool[id]` 时 `SF.C` 将其打包为 `(OID << 39) | 0 != 0`，与规范空指针 `NULL`（打包值 `0`）在数学上严格区分。
   - 后续只需 `LF.C` 读出 `oid_zero = (0, V=1, OID_id)`，再用 `RSTOID raw_va, va` 确保 `va` 的 `V=0`，最后 `ADD ptr, oid_zero, raw_va` 即可在 1 条指令内合成任意 `(va, V=1, OID_id)`！
2. **PC 域与 TLS 域的零偏移令牌**：
   - PC 域：`AUIPC t0, 0`（自带 `PC_SR`）→ `RSTOID raw, t0` → `SUB pc_zero, t0, raw` 得到 `(0, V=1, PC_OID)`；
   - TLS 域：对 `tp` 执行 `SETOID tp, tp` 分配线程独立域 OID，再 `RSTOID raw, tp` → `SUB tp_zero, tp, raw` 得到 `(0, V=1, TP_OID)`。之后程序通过 `tp + tprel` 访问 `__thread` 变量时硬件自动传播 `TP_OID`！
3. **三阶段防 ShadowReg 踩踏结构（`crypdom_loader.c`）**：
   - **Pass 1**：扫描所有带 `CRYPDOM_REC_RO` 标志的记录（如 `.rodata` 指针表），提前 `mprotect` 为 `PROT_READ | PROT_WRITE`；
   - **Pass 2（零外部调用的 `noinline` 叶函数）**：在无任何 syscall/函数调用的纯净执行窗口内完成 `oid_pool` 分配填充、全部记录的 `SF.D`/`SF.C` 加密，以及 `oid_pool` 清零，彻底杜绝外部函数普通 `sd`/`ld` 破坏 `pool_base` 的 `ShadowReg`；
   - **Pass 3**：`munmap(oid_pool)` 并将所有 `.rodata` 页恢复为 `PROT_READ`（随后 `rtld.c` 调用 `obj_enforce_relro` 锁定 `.got`/`.data.rel.ro`）。

---

## 3. Phase 2 验收结果（M4 + M5 Gate）

全部测试在 **2 核 SMP QEMU (`-cpu rv64,xcrypdom=true,crypdom-trace-faults=true -smp 2`) + OpenSBI v1.7 + FreeBSD 16.0** 上自动化通过：

- **M4 内核验收（`tests/kernel/m4_kernel_test.c`，11/11 PASS）**：
  - `T1a–T1d`：`PT_RISCV_CRYPDOM` 自动开启 `CDCSR.EN=1` 与有效 `PC_SR`/`SP_SR` 并传递 `AT_CRYPDOM_HEADER`；普通 ELF 以 `EN=0` 运行。
  - `T2`：4 个并发子进程经 `SWITCHS` 跨 200 次 SMP 上下文切换保持 `SKEY` 与 `ShadowReg` 完全隔离与完整。
  - `T3a–T3b`：`fork()` 子进程正确继承 `SKEY`/`ShadowReg`，且 PRNG 重新播种生成与父进程完全不同的密文/OID。
  - `T4`：在 `SWITCHS`（`EN=0`）外部调用期间触发 `SIGUSR1`，信号处理函数自动在 `EN=1` 下执行 CrypDom 指令，`sigreturn` 精确恢复原冻结 `ShadowReg`。
  - `T5`：分别翻转 `sf_crypdom_enc[0]`、`[10]`、`[19]` 任意 1 bit，3 次均在 `sys_sigreturn` 被立即 `SIGSEGV` 终止。
  - `T6`：`CAUSE_CRYPDOM_FAULT (24)` 精准投递 `SIGSEGV` 且 `si_code == SEGV_CRYPDOM (100)`、`si_addr == fault_va`。
  - `T7a–T7b`：`ptrace(PT_GETREGSET / PT_SETREGSET, NT_RISCV_CRYPDOM)` 完整往返验证。
- **M5 `rtld-elf` 加载器验收（`tests/kernel/m5_rtld_test.c`，9/9 PASS）**：
  - `T1`：通过重建的 `libc`/`libsys` 调用 `elf_aux_info(AT_CRYPDOM_HEADER)` 获取准确头地址。
  - `T2a–T2b`：全局指针（`F_DP`）与全局加密标量（`F_D`）在 `main()` 入口前已完成加密，链式 `LF.C -> LF.D` 准确还原。
  - `T3`：两级对象域链（`OID2 != OID1`）正常解密，跨域伪造指针解密出随机乱码。
  - `T4`：全局函数指针（`F_CP`）携带 `PC_SR` 解密并正常调用。
  - `T5a–T5b`：`.rodata` 指针数组（含规范 `NULL`）加载时加密、解密完全正确，且 `.rodata` 页已恢复 `PROT_READ`（写测试触发 `SIGSEGV`）。
  - `T6`：`.got` 槽位（`F_GP=4`）加解密正确。
  - `T7`：TLS `__thread` 加密标量与 TLS→全局指针链通过 `tp` 域准确解密。
  - `T8`：外部 `__raw` 指针通过 `SF.D`/`LF.D` 加密存放且还原后 `V == 0`。

---

## 4. 关键代码索引

- OpenSBI SMP `MKEY`：[crypdom_mkey.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/opensbi/lib/sbi/crypdom_mkey.c)、[sbi_hart.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/opensbi/lib/sbi/sbi_hart.c)
- FreeBSD ABI 与内核：[crypdom.h](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/sys/sys/crypdom.h)、[crypdom.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/sys/riscv/riscv/crypdom.c)、[swtch.S](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/sys/riscv/riscv/swtch.S)、[exec_machdep.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/sys/riscv/riscv/exec_machdep.c)、[ptrace_machdep.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/sys/riscv/riscv/ptrace_machdep.c)
- FreeBSD `rtld-elf` 与 `libsys`：[crypdom_loader.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/libexec/rtld-elf/crypdom_loader.c)、[rtld.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/libexec/rtld-elf/rtld.c)、[auxv.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/freebsd/lib/libsys/auxv.c)
- GDB regset 与显示：[riscv-fbsd-tdep.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/gdb/gdb/riscv-fbsd-tdep.c)、[riscv-fbsd-nat.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/gdb/gdb/riscv-fbsd-nat.c)、[riscv-tdep.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/repo/gdb/gdb/riscv-tdep.c)
- 验收测试：[m4_kernel_test.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/tests/kernel/m4_kernel_test.c)、[m5_rtld_test.c](file:///home/zyy/work/sigriscv/riscv-spike-sdk-new/tests/kernel/m5_rtld_test.c)
