# Phase 3 技术教程：CrypDom 编译器与链接器架构重构（LLVM 22 / Clang / LLD / `libcrypdom`）

> 对应里程碑：**M6（MC + Intrinsics + LLD）→ M7（Clang AST/Sema/CGCrypDom + EarlyLower）→ M8（RISC-V Backend + `libcrypdom` + 8-Config 全栈 E2E Gate）**。
> 本教程系统总结新 `crypdom` 编译器相较旧 `SigRISCV` 原型在前端类型驱动、中端 IR 表示、链接器元数据合并、后端寄存器分配/栈帧降级、以及外部 C 库/回调兼容上的全部核心设计与工程踩坑经验。

---

## 1. 为什么旧 `SigRISCV` 编译器必须彻底推倒重构？

旧版 `SigRISCV` 将大部分加解密逻辑放在 **LLVM 后端（MachineInstr / GPR 层）或晚中端（`RISCVTypeRecovery`）**，导致 5 个结构性硬伤：

| 痛点 | 旧 `SigRISCV` 实现 | 新 `CrypDom` 实现（Phase 3） |
| :--- | :--- | :--- |
| **类型信息丢失** | 到了 LLVM IR（opaque `ptr`）和 `MachineInstr`（统一 `i64` GPR）层后，指针与整数已无法区分，被迫写极其脆弱的 `RISCVTypeRecovery` 去猜 `memcpy`/结构体类型 | **Clang AST 源头标注（`CGCrypDom`）**：在类型信息 100% 完备的 Clang AST 层直接生成 `!crypdom` 元数据，彻底删除 `RISCVTypeRecovery` |
| **只支持 `-O2`** | 依赖 `-O2` 下的 `SROA`/`Mem2Reg` 形态，`-O0`/`-O1`/`-O3` 均易崩溃 | **全优化等级原生支持（`-O0/-O1/-O2/-O3`）**：在 `PipelineStartEPCallback`（`-O1..-O3` 先跑一次 `PromotePass`，`-O0` 直接降级）把 `!crypdom` 降级为不透明但 `ArgMemOnly` 的 CrypDom Intrinsics |
| **`memcpy`/结构体赋值脆弱** | 靠后端启发式扫描 `memcpy` 并试图反推每个 8-byte 槽是否为指针，误判率极高 | **AST 字段展开**：`EmitAggregateCopy`、`CheckAggExprForMemSetUse`、`EmitNullInitialization`、`CGBuiltin` 在 Clang 前端直接按 `ASTRecordLayout` 递归收集所有受保护的 8B 槽并生成显式 `lf.{c,d}`/`sf.{c,d}` 序列 |
| **Spill 无法区分指针/数据** | 寄存器溢出时盲目全加密或错把指针当普通数据 `sd`/`ld`，在寄存器压力大或 `-O0` 下丢失 `ShadowReg` | **Pre-RA MachineSSA 3 态格（`{PlainData, RandData, DomPtr}`）+ On-Demand 分类器 + Post-PEI MIR 验证器**，支持 `-mcrypdom-spill={ptr-only,all}` |
| **不支持 `__rand` / `__raw` / 回调** | 仅保护指针，无数据加密开关，无法安全回调，无系统头文件 ABI 隔离 | **完整类型限定符 `__raw`/`__rand`** + `-mcrypdom-protect-data={rand-only,all-64bit}` + `-mcrypdom-fid-mode={role,per-field,off}` + **系统头文件自动 `__raw`** + **`libcrypdom`** |

---

## 2. 四层流水线总览：把每个决策放到信息最完备的层次

新编译器严格遵守 **"在信息最完整的层次做决定，用 Verifier 守住每层不变量"** 的工程原则：

```text
[Clang Sema & AST]        严格 8B 对齐检查 + -Wcrypdom-callback 诊断 + 系统头文件自动 __raw
        │
        ▼
[Clang CGCrypDom]         给标量 load/store 贴 !crypdom；展开聚合拷贝/零初始化/memcpy；
        │                 发射全局变量 .crypdom_meta；标记外部/raw 调用 "crypdom-raw-call"
        ▼
[PipelineStart: EarlyLower] (-O1..-O3 先跑 PromotePass/mem2reg)
        │                 1) 全局符号 .crypdom_got 间接访问 + 跨 TU .crypdom_meta
        │                 2) 逃逸栈 alloca 插入 llvm.riscv.crypdom.setoid
        │                 2.5) main() 自动调用 __crypdom_wrap_argv / __crypdom_wrap_envp
        │                 3) 外部 raw 调用返回值重打标 (2-ALU delta 或 non-null SETOID)
        │                 3.5) 外部 raw 全局变量 (stdout/stderr/optarg) 指针加载打标
        │                 4) !crypdom load/store 降级为 ArgMemOnly Intrinsics (lf.{c,d}/sf.{c,d})
        │                 5) CrypDomIRVerifier 校验（零残留 !crypdom、__raw 内零 CrypDom）
        ▼
[Standard LLVM Opts]      -O1/-O2/-O3 全套中端优化照常运行（因为 lf/sf 是 ArgMemOnly！）
        ▼
[RISC-V Backend]          ISel: raw 调用 -> PseudoCD_SWITCHS_{DIR,IND}；禁止 SELECT->AND 破坏 ShadowReg
        │                 Pre-RA: RISCVCrypDomVRegClassifier 3 态固定点格
        │                 RA: storeRegToStackSlot/loadRegFromStackSlot 精确选择 sf.c/sf.d/sd
        │                 PEI: 零额外访存 SavedSPReg + CALLEESAVE/CALLEERESTORE 栈帧
        │                 Post-PEI: CrypDomMIRVerifier 校验（含 Spill LoadMask ⊆ StoreMask）
        ▼
[LLD CrypDomSection]      合并全程序 .crypdom_meta -> 跨 TU 符号 OID 去重 -> 按 OutputSection 写 RO 标志
                          -> 合成 PT_RISCV_CRYPDOM (0x70000010) 交由 FreeBSD rtld-elf 启动加密
```

---

## 3. 核心设计亮点与新旧对比

### 3.1 前端 `CGCrypDom` 与系统头文件"零侵入"ABI 策略

真实 C 程序（SPEC2006、Nginx、SQLite、Git）会大量引用 FreeBSD 系统头文件里的结构体和全局符号（`FILE *stdout`、`struct sigaction`、`struct iovec`、`optarg`、`environ`）。如果把 `struct sigaction` 里的指针字段加密，传给未插桩的 `libc` `sigaction()` 时就会读到密文而崩溃。

我们的解决方案位于 `clang/include/clang/AST/CrypDomUtils.h` 与 `clang/lib/CodeGen/CGCrypDom.cpp`：
1. **系统头文件自动 `__raw` 判定（不误伤用户跨 TU 符号）**：
   - 仅当未定义的外部函数声明位于**系统头文件**（`SourceManager::isInSystemHeader`）且不在 `libcrypdom` 白名单（`qsort`/`bsearch`/`getopt`/`getopt_long`/`pthread_create`/`pthread_join`）时，才自动贴 `"crypdom-raw"` 走 `SWITCHS`；用户工程自身头文件中的跨 TU `extern` 函数保持普通 CrypDom 调用；
   - 同理，仅当未定义的外部全局变量声明位于**系统头文件**（如 `stdout`/`stderr`/`optarg`/`environ`）时自动视为 `__raw`（普通 `ld`/`sd`）；用户工程跨 TU `extern` 全局变量仍走 `.crypdom_got` 加密保护；
   - **定义在系统头文件中的 `RecordDecl`** 自动视为 `__raw` 结构体，与 `libc`/内核 ABI 100% 二进制兼容；
   - **安全与性能原则**：若后续真实基准中出现"用户自实现覆写系统头文件符号"或"非系统路径的未插桩三方库"，绝不在链接期做可能破坏 OID 绑定的激进改写，而是以零运行时开销的显式 `__raw`/白名单或 LLD 链接期硬检查守住安全与性能底线。
2. **无缝衔接 `EarlyLower` Step 3 & Step 3.5**：
   - 从 `__raw` 全局变量加载出来的非空指针（如 `FILE *f = stderr;`）自动走一次非空 `setoid`，使其可以直接存入 CrypDom 局部变量或结构体（`sf.c` 要求 `V==1`）；
   - 调用 `__raw` 库函数返回子指针（如 `strchr(buf, ':')`、`strstr`、`memchr`、`fgets`、`strcpy`）时，用 **2 条 ALU 指令** 继承 `arg0` 的原始 OID，而不是盲目 `setoid` 分配新 OID：
     ```llvm
     %base_raw = call ptr @llvm.riscv.crypdom.rstoid(ptr %arg0)
     %delta    = sub i64 (ptrtoint %res), (ptrtoint %base_raw)
     %derived  = getelementptr i8, ptr %arg0, i64 %delta
     %out      = select (icmp eq %res, null), ptr null, ptr %derived
     ```
     这样 `strchr(buf, ':')` 返回的指针与 `buf` 共享**同一个对象 OID**，对其做 `lf.c`/`sf.c` 访问或指针相减 `p - buf` 均 100% 合法！

### 3.2 `ArgMemOnly` Intrinsics：兼顾优化能力与语义安全

为何在 `PipelineStart` 就将 `!crypdom` 降级为 Intrinsics，而不是留到后端？
- 如果留到后端，中端 `GVN`/`SROA`/`MemCpyOpt`/`InstCombine` 会把带 `!crypdom` 的 `load`/`store` 合并成 `i128`、拆分成 `i32`、转成 `llvm.memcpy` 或直接丢弃 metadata；
- 在 `PipelineStart`（先跑一次 `PromotePass` 把绝大多数非逃逸局部指针提升到 SSA 寄存器！）立即把剩余的内存访问降级为 `llvm.riscv.crypdom.{lf,sf}.{c,d}`：
  - `lf.{c,d}` 标记为 `IntrReadMem` + `IntrArgMemOnly`，`sf.{c,d}` 标记为 `IntrWriteMem` + `IntrArgMemOnly`；
  - 于是中端 `LICM`、`GVN`、`DSE`、`LoopVectorize` 仍能准确做别名分析（它们知道 `lf`/`sf` 只读写指针参数指向的内存），同时**绝不会**破坏 8 字节对齐或加密形式！

### 3.3 Pre-RA MachineSSA 3 态格 + On-Demand 分类器 + Spill 一致性验证

在寄存器分配（Register Allocation）发生栈溢出（Spill）时，不同类别的 GPR 必须使用匹配的指令：
- `DomPtr`（`V==1` 指针或可能为 `NULL` 的指针）→ **`CD_SF_C` / `CD_LF_C`**（保留 26-bit `ShadowReg`）；
- `RandData`（或 `-mcrypdom-spill=all` 下的 `PlainData`）→ **`CD_SF_D` / `CD_LF_D`**；
- `PlainData`（`-mcrypdom-spill=ptr-only`）→ 普通 **`SD` / `LD`**（零加解密开销）。

我们通过三层协同实现 100% 精确分类（`RISCVCrypDomVRegClassifier.cpp`）：
1. **Pre-RA 固定点格**：在 `addPreRegAlloc()` 对 MachineSSA 跑固定点迭代，建模硬件真实 `ShadowReg` 传播规则（`CD_LF_C`/`CD_SETOID`/`AUIPC`/`ADDI`/`ANDI`/`ADD`/`SUB`/`PHI`/`Select_GPR`、`COPY` 入参与指针返回值、`CD_RSTOID` 清零），并用需求反推处理间接 CrypDom 调用返回值。
2. **On-Demand 子 VReg 分类器**：`Greedy` RA 的 `SplitKit` 和 `InlineSpiller` 会在分配期间动态分裂产生新的虚拟寄存器，按需沿 def/COPY/PHI 链和 use 点追溯到已分类祖先或调用点。
3. **Post-PEI MIR Verifier**：在 `addPreEmitPass()` 强制校验：
   - `__raw` 函数内零 CrypDom 指令；
   - 所有 `lf`/`sf` 偏移 8 字节对齐且在 `[-2048, 2040]`、FID 在 `[0, 7]`；
   - **每个 Spill Slot 满足 `LoadMask ⊆ StoreMask`**（允许 `StackSlotColoring` 在不相交活跃区间复用同一槽位，但一旦出现 `CD_SF_C` 配 `LD` 或 `SD` 配 `CD_LF_C` 立即在编译期报错拦截！）。

### 3.4 零额外访存的 `SavedSPReg` + `CALLEESAVE`/`CALLEERESTORE` 栈帧协议

旧版实现保存/恢复调用者 `sp`（及其 `ShadowReg`）设计复杂，且在含帧指针（`hasFP`）或变长数组+过对齐（`hasBP`）时极易出错。新版采用完全无额外内存访问的 **`SavedSPReg` + `t3 (X28)`** 协议（`RISCVFrameLowering.cpp` & `RISCVRegisterInfo.cpp`）：

```asm
; Prologue:
mv          t3, sp                     ; 1. 将调用者 (sp, V_caller, OID_caller) 暂存到 t3 (大栈帧时 adjustReg 用 t0/t1，绝不冲突!)
addi        sp, sp, -FrameSize         ; 2. 分配当前栈帧 (若大栈帧则经由 t0/t1)
setoid      sp, sp                     ; 3. 为当前栈帧分配全新唯一 SP_OID
calleesave  seq, CSOff(sp)             ; 4. 硬件原子保存 vmap + [ra,] s0..sK (含 SavedSPReg 原值!)
mv          SavedSPReg, t3             ; 5. 将调用者完整 (sp, SR[sp]) 保存在 SavedSPReg 中!

; Epilogue:
mv          t3, SavedSPReg             ; 1. 取出调用者完整 (sp, SR[sp])
calleerestore seq, CSOff(sp)           ; 2. 硬件原子恢复 vmap + [ra,] s0..sK (含调用者原 SavedSPReg!)
mv          sp, t3                     ; 3. 一步恢复调用者 (sp, V_caller, OID_caller)!
ret
```

- **动态选择 `SavedSPReg`**：`!hasFP` 用 `s0 (X8)`，`hasFP && !hasBP` 用 `s1 (X9)`，`hasFP && hasBP`（如 VLA + `__attribute__((aligned(64)))`）用 `s2 (X18)`；
- **叶函数零开销**：若 `FrameSize == 0` 且无须保存任何 CSR，完全不保留 `SavedSPReg`，Prologue/Epilogue 为空（0 指令开销）；
- **统一兼容 `V_caller == 0` 和 `V_caller == 1`**：无论从 `crt1.o` 进 `main()`、从 `libthr` 进线程入口、还是从信号栈进入 Handler，完全一套指令无需分支判断！

---

## 4. 工程实战中捕获的 6 个深度编译器/系统 Bug（宝贵排错经验）

Phase 3 通过 8-Config E2E 套件和 `CrypDomMIRVerifier` 提前暴露并彻底根治了 6 个极难排查的隐蔽问题：

1. **`InlineSpiller` COPY-Folding 执行顺序导致 `CD_SF_C` 配普通 `LD`（被 `CrypDomMIRVerifier` 1 秒抓获！）**
   - **根因**：`TargetInstrInfo::foldMemoryOperand` 在把 `$x11 = COPY %vreg` 折叠成 `loadRegFromStackSlot` 时传入了空的 `VReg = Register()`，且调用时机早于 `storeRegToStackSlot`。此时 `FI` 的分类尚未写入缓存，`DstReg` 又是物理寄存器 `$x11`，于是退化成了普通 `LD`！
   - **修复**：在 `TargetInstrInfo.cpp` 传入真实的 `FoldedVReg = MI.getOperand(Ops[0]).getReg()`；并在 `RISCVInstrInfo::foldMemoryOperandImpl` 禁止对加密 Spill Slot 做窄化加载折叠（`LW`/`LBU`）。

2. **`SelectionDAG` 把 `select c, ptr, 0` 优化为 `and (-c), ptr`，静默清空 `ShadowReg`！**
   - **根因**：`-O1` 及以上优化等级下，`RISCVISelLowering.cpp` 的 `lowerSelectToBinOp` 和 `PerformDAGCombine(RISCVISD::SELECT_CC)` 都会把 `cond ? ptr : NULL` 重写为无分支 `and (seqz - 1), ptr`，而硬件 `AND` 会清零 `ShadowReg.V`！
   - **修复**：在两处均对 CrypDom 函数中的非双常量 64-bit `SELECT`/`SELECT_CC` 禁用位运算改写，回落到 `SELECT_CC`（保留 32-bit 与纯常量无分支优化，100% 保护任意 C 代码里的三目指针表达式）。

3. **`SWITCHS` 冻结的 `ShadowReg[a0/a1]` 残留导致 `-mcrypdom-spill=all` 触发 `sf.d` 异常**
   - **根因**：`SWITCHS` 在 `EN=0` 期间冻结全部 `ShadowReg[1..31]`。当带标签指针作为 `arg0 (a0)` 传给 `libc` 函数（如 `strcmp(p1, p2)`），`libc` 返回整数 `0` 写回 `a0`，返回 `EN=1` 后 `SR[a0]` 仍残留旧的 `V=1`！随后 `sf.d` 溢出该整数时触发硬件规则冲突。
   - **修复**：在 `RISCVAsmPrinter.cpp` 展开 `PseudoCD_SWITCHS_{DIR,IND}` 时，于 `switchs` 返回点紧跟两条单周期 ALU 指令 `rstoid a0, a0; rstoid a1, a1`。

4. **`MachineScheduler` 与入口块 Live-In 对 `isCallReturnDomPtr` 的双重干扰**
   - **根因**：(a) `evalInstruction` 先检查入口块 `isLiveIn(a0)` 再检查 `isCallReturnDomPtr`，导致 `main(int argc, ...)` 入口块内 `__crypdom_wrap_argv` 返回的 `a0` 被误判为 `PlainData`；(b) `MachineScheduler` 把无关 `auipc` 调度到 `PseudoCALL` 与 `COPY %v, a0` 之间，导致旧循环提前 `break`。
   - **修复**：优先判定 `isCallReturnDomPtr`，且向后遍历直到遇到真正 `modifiesRegister(X10)` 的指令；同时补全 `classifyCrypDomVRegOnDemand` 对 `SplitKit` 子 VReg 的完整追溯。

5. **LLD `.crypdom_got` 合并进可写 RW 段后被误标 `CRYPDOM_REC_RO`**
   - **根因**：`mergeCrypDomMetaSections` 按输入节 `.crypdom_got` 的标志判断是否只读，但合并进 `.data`（RW `OutputSection`）后，`rtld-elf` 对该页 `mprotect(PROT_READ)` 把紧邻的可写全局变量也锁成只读导致写崩溃。
   - **修复**：推迟到 `CrypDomHeaderSection::writeTo()` 时根据最终 `OutputSection->flags & SHF_WRITE` 计算 `CRYPDOM_REC_RO`。

6. **`pthread_create` 嵌套在 `SWITCHS` 中导致新线程永久卡在 `CDCSR.EN == 0` & `-lpthread` 链接顺序**
   - **根因**：(a) `libcrypdom` 的 `pthread_create` 通过 `SWITCHS`（临时 `EN=0`）调用 `libthr` 的 `thr_new`，内核 `crypdom_copy_thread` 误拷贝了父线程的临时 `EN=0` 而非进程的 `p_crypdom_enabled`；(b) 用户显式传 `-lpthread` 时位于默认 `-lcrypdom` 之前，导致 `lld` 直接绑定到 `libthr.so.3`；(c) `-mcrypdom-fid-mode=off` 下 `argv` 的 FID 为 `0`，需与 `libcrypdom` 对齐。
   - **修复**：内核 `crypdom_copy_thread` 依据 `td->td_proc->p_crypdom_enabled` 为新线程初始化 `CDCSR_EN` 和独立 `SP_OID`；Clang 驱动用 `--push-state --whole-archive -lcrypdom[_fidoff] --pop-state` 链接（并将 `libcrypdom` 公共符号设为 `__attribute__((weak))`，允许用户自定义 `getopt`/`qsort` 零冲突覆盖）。

---

## 5. Phase 3 验收结果汇总

所有 3 个里程碑 Gate 均在 **2-CPU SMP QEMU + FreeBSD 16.0** 上实机通过：
- **M6 Gate**（`tests/llvm/run_m6_gate.sh`）：10 条指令 + 43 CSRs LLVM MC vs GDB 比特一致、非法偏移/FID 拒收、6 条 IR Intrinsics 降级、LLD 跨 TU `.crypdom_meta` 合并与 `m6_lld_test` 实机 100% PASS；
- **M7 Gate**（`tests/llvm/run_m7_gate.sh`）：严苛 8B 对齐拒收、`-Wcrypdom-callback` 精准告警、`-O0/-O1/-O2/-O3` + `all-64bit` + `fid-mode={role,per-field,off}` 全部通过 `CrypDomIRVerifier`；
- **M8 Gate**（`tests/llvm/run_m8_gate.sh`）：涵盖跨 TU 全局/TLS、指针链、`calloc`/`memcpy`/`memmove`/`memset`、4KB 大栈帧、VLA+64B 对齐、24 活跃寄存器溢出压测、函数指针、`__raw` 回调、`libc` `SWITCHS`、`argv`/`envp`/`getopt`、`qsort`/`bsearch`、信号、SMP `fork`、`pthread_create`/`pthread_join` 及 2 项红队篡改必触发 `SIGSEGV` 的 **54 项断言 × 8 种编译配置 = 432/432 100% PASS**！
