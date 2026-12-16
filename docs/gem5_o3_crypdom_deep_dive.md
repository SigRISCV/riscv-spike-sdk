# gem5 O3CPU CrypDom 全套微架构扩展代码级深度教程

> **面向读者**：学过大学本科《计算机体系结构》（经典 5 级流水线、Tomasulo 乱序执行、寄存器重命名 RAT、物理寄存器堆 PRF、发射队列 IQ、加载存储队列 LSQ 与 Store-to-Load Forwarding、重排序缓存 ROB 与精确异常），但不熟悉 gem5 内部源码的同学。
> **阅读方式**：本文在展开每一个硬件模块前，都会先用大白话科普它在标准 gem5 O3CPU 里的背景原理，再承接上一篇编译器教程产出的真实 RISC-V 汇编作为 **Running Demo**，逐周期展示各个硬件队列与状态表的真实演进。文中所有文件名、类名、数据结构与代码片段均直接取自 `repo/gem5`（`crypdom` 分支，`51` 个改动文件，O3CPU 核心改动仅约 `336` 行，**额外片上 SRAM 开销为 `0 B`**）。

---

## 第 0 章：全景热身——在乱序处理器里实现 CrypDom 的四大挑战

### 0.1 背景科普：gem5 的 `BaseO3CPU` 乱序核长什么样？
本科课本里的 Tomasulo 算法经过现代化演进，就是 gem5 的 `BaseO3CPU`（本文实测配置：**1.0 GHz、8-wide 宽发射、192 项 ROB、64 项 IQ、32 项 LQ、32 项 SQ、256 项物理寄存器堆 PRF、16 KiB L1I / 64 KiB L1D / 256 KiB L2**）。

一条普通指令在 `BaseO3CPU` 里要走过 **7 个核心阶段**：
1. **Fetch（取指）**：根据分支预测器（`TournamentBP` + 4096 项 BTB + 16 项 RAS 返回地址栈）从 L1I 取指；
2. **Decode（译码）**：把 32 位机器码变成 `StaticInst` 对象；如果是复杂宏指令（`MacroInst`），在此拆成多条简单微操作（`MicroInst`）；
3. **Rename（重命名）**：查**寄存器重命名表（RAT / `UnifiedRenameMap`）**，把逻辑寄存器 `x1..x31` 映射到 256 个物理寄存器，彻底消除 WAR/WAW 假依赖，并把旧映射记入 `historyBuffer` 以便分支预测错时回滚；
4. **Dispatch & Issue（派发与发射）**：指令同时进入 **ROB（重排序缓存，保证按顺序提交）**、**IQ（发射队列，乱序等待源操作数在记分牌 `Scoreboard` 就绪）**，访存指令额外分配 **LQ/SQ（加载/存储队列）** 槽位；
5. **Execute & LSQ（执行与访存）**：普通 ALU 指令进功能单元算出结果；访存指令分两半执行——前半 **`initiateAcc()`** 算有效地址 `EA` 并交给 `LSQUnit`，后半等数据从 SQ 前递或 L1D 回来再执行 **`completeAcc()`**；
6. **Writeback（写回）**：结果写入物理寄存器堆 PRF，在 `Scoreboard` 上标为“就绪”，唤醒 IQ 里等待它的后续指令；
7. **Commit（提交）**：ROB 头部指令若已完成且无异常，按程序顺序正式提交架构状态、释放旧物理寄存器；若携带 `Fault`（异常）或分支预测错，立即 **Squash（冲刷）**所有年轻指令并恢复 RAT！

### 0.2 把 CrypDom 塞进 O3CPU，有哪 4 个棘手的微架构难题？
1. **隐藏影子寄存器怎么乱序？** 31 个 26-bit `ShadowReg`（`1-bit V + 25-bit OID`）几乎每条指令都在读/写/传播，难道要从头重写一套影子 RAT、影子 PRF 和影子回滚历史栈？
2. **跨库调用 `SWITCHS` 怎么避免全流水线冲刷？** 调用 `libc` 时要冻结 31 个 `ShadowReg`，返回时解冻——如果粗暴地把 `SWITCHS` 设为串行化指令（排空 192 项 ROB），每次调 `strlen`/`printf` 都要丢掉几十拍！
3. **`CALLEESAVE` / `CALLEERESTORE` 宏指令怎么不堵死流水线？** `calleerestore` 需要先从内存读并解密 64-bit V-bitmap（耗时 5~7 拍），才能知道后面 10 个寄存器哪个要解密——难道后面 10 个加载指令要傻傻卡在 IQ 里等 7 拍才能去读 L1D？
4. **QARMAv2-64 解密延迟（1/2/3 周期）怎么融入 LSQ，又不加任何片上 SRAM Cache？** 如果刚被 `sf.c` 存进 Store Queue 的加密指针下一拍就被 `lf.c` 读出来，能不能既保证 100% 密码学安全、又省掉整整 3 周期的解密开销？

### 0.3 全景微架构改造图与贯穿全文的 Running Demo

```mermaid
flowchart TB
    subgraph S12["Fetch & Decode (arch/riscv/isa/)"]
        D1["① operands.isa: 定义 SrReg (优先级20..25)\n映射到闲置的 CCRegClass[0..32]"]
        D2["② basic.isa: cdAutoClearSr() 自动清零\nadd/addi/sub 走 cdPropagateAdd/Sub"]
        D3["③ insts/crypdom.cc: 宏指令微码裂解\nCalleeSave -> N*SaveReg + VmapStore\nCalleeRestore -> VmapLoad(Ureg0) + N*RestoreReg"]
    end

    subgraph S3["Rename (src/cpu/o3/rename.cc + dyn_inst.hh)"]
        R1["① 复用 UnifiedRenameMap + 256 物理 CCReg\n零代码获得 ShadowReg 乱序重命名与精确回滚"]
        R2["② 零冲刷推测冻结栈 cdFreezeHist\n冻结期将 CCReg 重命名映射为无效 RegId()"]
        R3["③ Ureg0 发射去阻塞:\nisCrypDomRestoreReg && src_idx==1 直接 markReady!"]
    end

    subgraph S45["Issue / Execute / LSQUnit (src/cpu/o3/lsq_unit.cc)"]
        L1["① SQEntry 扩展轻量 CrypDomTweakTag\n(active, r, fid, priv, oid)"]
        L2["② Tweak-Checked STLF (LSQUnit::read)\n精确 8B 且 Tweak 匹配 -> 0 周期解密直出!\nU-mode 失配 -> 立即抛 CrypDomFault!"]
        L3["③ 全流水线解密单元 (crypdomDecryptDelay)\nII=1, 延迟=dec_lat, WritebackEvent 异步唤醒\n+ crypdomVmapReady() 同步 Ureg0 记分牌"]
    end

    subgraph S6["ROB Commit & 精确异常 (o3/commit.cc + isa.cc)"]
        C1["① noSquashFromTC 保护 updateMiscRegs 同步"]
        C2["② CrypDomSwitchReturnFault 先置 NPC=target 护 RAS"]
        C3["③ mret/sret 标 IsSquashAfter -> 触发 Rename 重同步"]
    end

    S12 --> S3 --> S45 --> S6
```

**贯穿全文的 Running Assembly Demo**（承接上一篇编译器教程的 `run_list` + `alloc_tasks` 核心片段，浓缩了 4 大典型微架构场景）：

```asm
# === 场景 1: 函数入口宏指令保存 + 指针算术传播 ===
0x1000: calleesave 0x12, 0(sp)      # 保存 ra, s0, s1 (共 3+1=4 条微操作)
0x1004: setoid     s0, a0           # 为新分配结构体签发新 OID (如 0x1A3)
0x1008: addi       s1, s0, 16       # 指针算术 -> 硬件自动把 s0 的 ShadowReg 传给 s1！

# === 场景 2: 加密存储后紧跟加密加载 (Tweak-Checked STLF 命中 vs 攻击拦截) ===
0x100c: sf.c       a1, 0(s1), 2     # 把受保护指针 a1 加密存入 [s0+16], Tweak=(OID=0x1A3, r=1, FID=2)
0x1010: lf.c       t0, 0(s1), 2     # 合法读取同地址 -> 命中 SQ, Tweak 一致, 0 周期解密直出！
# (对照攻击指令: lf.c t0, 0(s1), 1 -> FID 错配, 触发 STLF CrypDomFault!)

# === 场景 3: 跨域调用 libc (零冲刷 Shadow-RAT 冻结与解冻) ===
0x1014: switchs    ra, t1           # 冻结 31 个 ShadowReg, 记录 exit_pc = 0x1018, 跳往 printf@plt
        ... (libc 内部数百条普通指令自由读写所有 GPR，但完全不碰受保护域的 ShadowReg!) ...
        ret                         # 跳回 0x1018 -> Rename 发现 PC == cdSpecExitPc, 零冲刷解冻!

# === 场景 4: 函数返回宏指令恢复 (Ureg0 去阻塞提前发射 + 流水线重叠解密) ===
0x1018: calleerestore 0x12, 0(sp)   # 恢复 Vmap(Ureg0) + ra, s0, s1 (共 1+3=4 条微操作)
0x101c: ret
```

---

## 第 1 章：体系结构状态与密码学引擎——巧借 `CCRegClass` 的神来之笔

### 1.1 背景科普：gem5 的寄存器分类与 `StaticInst` / `DynInst` / `ExecContext`
在 gem5 中，有三个高频核心概念必须先分清：
- **寄存器分类（`RegClass`）**：gem5 把 CPU 物理寄存器分成几个独立的池子：`IntRegClass`（整数）、`FloatRegClass`（浮点）、`VecRegClass`（向量）、`CCRegClass`（条件码寄存器，如 ARM 的 NZCV）。每个池子都有自己独立的物理寄存器堆（PRF）和重命名表（RAT）。
- **`StaticInst` vs `DynInst`**：
  - `StaticInst` 是**静态指令模板**（对应程序里 `0x1010` 地址那条 `lf.c`，全局缓存一份，记录它是读还是写、源操作数索引是什么）；
  - `DynInst` 是**动态指令实例**（循环执行 100 次，就会创建 100 个 `DynInst`，每个都有唯一递增的序列号 `seqNum`，记录它重命名后的物理寄存器号、算出的虚拟地址 `EA`、是否被 Squash、携带的 `Fault`）。
- **`ExecContext` vs `ThreadContext`**：
  - `ExecContext`（`xc`）是指令在流水线**推测执行期**看到的上下文（在 O3CPU 里就是 `DynInst` 自己！读写寄存器实际访问的是重命名后的物理寄存器）；
  - `ThreadContext`（`tc`）是**已提交的权威架构态**（Commit 后的寄存器和 CSR）。

### 1.2 核心设计：为什么把 26-bit `ShadowReg` 映射到 `CCRegClass`？
**RISC-V 标准架构没有条件码寄存器**，所以 gem5 RISC-V 的 `CCRegClass` 原本是完全闲置的！
我们在 `src/arch/riscv/crypdom.hh` 和 `src/arch/riscv/regs/misc.hh` 中，将 CrypDom 的 33 个隐藏影子寄存器直接定义在 `CCRegClass` 中：
- `ccRegClass[0..31]` 对应 `sr0..sr31`（其中 `sr0` 恒为 0）；
- `ccRegClass[32]` 对应 `sr_ureg0`（专供 `calleerestore` 微操作内部使用的重命名 V-bitmap 暂存器）；
- 配置 256 个物理 `CCReg`（`numPhysCCRegs = 256`）。

**这一设计的“白嫖”红利极其惊人**：
1. 无需改动 O3CPU 的 `UnifiedRenameMap`、FreeList、PRF 或 `historyBuffer` 哪怕一行核心重命名算法；
2. 任意两条并行执行的指令若修改同一个 `sr_i`，自动被分配到两个不同的物理 `CCReg`，**完全消除 WAW/WAR 假依赖**；
3. 一旦发生分支误预测 Squash，O3CPU 原本的 `Rename::doSquash()` 会自动沿着 `historyBuffer` 把所有推测改写的 `ShadowReg` 精准还原到误预测前的物理寄存器，**0 延迟精确回滚**！

每个 26-bit `ShadowReg` 的位布局（`src/arch/riscv/crypdom.hh`）：
```
 25   24                                  0
+---+--------------------------------------+
| V |              25-bit OID              |
+---+--------------------------------------+
  ^                   ^
  |                   +-- 对象域标识 (非 0 表示有效受保护对象)
  +-- 有效性位 (1 = 携带有效受保护指针域, 0 = 普通数据/NULL)
```

### 1.3 64-bit 指针原地打包与 QARMAv2-64-128 加密引擎
**64-bit 指针如何在不增加任何内存占用的前提下，同时存下 39-bit 地址和 25-bit OID？**
在 RISC-V Sv39 虚拟内存模式下，合法虚拟地址只有低 39 位有效（`bits[38:0]`），高 25 位（`bits[63:39]`）原本只是第 38 位的符号扩展冗余位！
看 `src/arch/riscv/insts/crypdom.cc` 中的真实打包/解包代码：

```
64-bit 指针明文打包格式 (在送入 QARMAv2-64 加密之前):
 63                  39 38                                       0
+----------------------+------------------------------------------+
|     25-bit val_oid   |            39-bit Sv39 VA                |
+----------------------+------------------------------------------+
  来自 val_sr[24:0]             来自 val[38:0] (低 39 位有效地址)
```

```cpp
// src/arch/riscv/insts/crypdom.cc —— sf.c 存储时的角色检查与明文打包
if ((val_sr & CRYPDOM_SR_VALID) != 0) {
    uint32_t val_oid = static_cast<uint32_t>(val_sr & CRYPDOM_SR_OID_MASK);
    if (val_oid == 0)
        return makeCrypDomFault(xc, isa, ea, "sf.c source has V==1 with OID==0");
    plain = (static_cast<uint64_t>(val_oid) << CRYPDOM_VA_BITS) |
            (val & CRYPDOM_VA_MASK);
} else if (val == 0) {
    plain = 0; // NULL 指针同样送入 QARMAv2-64 加密，零明文泄露！
} else {
    // 安全拦截：试图用普通非零整数伪造指针写入受保护指针槽！
    return makeCrypDomFault(xc, isa, ea, "sf.c source is non-null ordinary data (V==0)");
}
ct = isa->crypdomEnc(plain, /*form_r=*/1, oid, fid, ea, kh, kl);
```

而在 `CrypDomLoadInst::completeAcc()` 读取解密后，硬件反过来把高 25 位拆回目的寄存器的 `ShadowReg`，把低 39 位符号扩展（`cdSext39(pt)`）写回目的通用寄存器：

```cpp
// src/arch/riscv/insts/crypdom.cc —— lf.c 加载完成后的解密与拆包
uint64_t pt = isa->crypdomDec(ct, _isCap ? 1 : 0, oid, _fid, ea, kh, kl);
bool is_u = (xc->tcBase()->readMiscRegNoEffect(MISCREG_PRV) == PRV_U);
if (_isCap && is_u) {
    uint32_t new_oid = static_cast<uint32_t>((pt >> CRYPDOM_VA_BITS) & CRYPDOM_SR_OID_MASK);
    xc->setRegOperand(this, 0, cdSext39(pt));                                  // 写回通用寄存器 rd
    xc->setRegOperand(this, 1, new_oid != 0 ? (CRYPDOM_SR_VALID | new_oid) : 0); // 写回影子寄存器 sr_rd
} else {
    xc->setRegOperand(this, 0, pt);
    xc->setRegOperand(this, 1, RegVal(0));
}
```

---

## 第 2 章：Decode 级——ISA 自动传播与 CSR-Free 宏指令裂解

### 2.1 背景科普：gem5 的 ISA 描述语言（`.isa`）与宏指令裂解
gem5 不会让人手写几百个 C++ 指令类，而是提供了一套类似 Python 的 `.isa` 模板引擎（`operands.isa`、`decoder.isa`、`formats/*.isa`），编译 gem5 时自动生成 `decoder-g.cc.inc` 和 `exec-g.cc.inc`。
对于复杂指令（一次访问多个内存地址，如 `calleesave`/`calleerestore`），乱序核的 LSQ 要求**每条访存指令最多只产生 1 个内存地址**，所以必须在 Decode 阶段把一条 `RiscvMacroInst` 裂解（Crack）成若干条 `RiscvMicroInst` 微操作，分别标记：
- `setFirstMicroop()` / `setLastMicroop()`（标识宏指令起止边界）；
- `setDelayedCommit()`（保证整条宏指令原子提交——如果中间某条微操作发生缺页异常，整条宏指令一起回滚重来！）。

### 2.2 普通指令的 ShadowReg 自动传播与自动清零
如果修改了上百条普通 RISC-V 指令的译码逻辑，最怕两件事：一是破坏原有操作数编号导致 gem5 内部断言崩溃；二是漏清某条算术指令的 `SrRd` 留下安全漏洞。

我们用两个极简机制一劳永逸解决：
1. **操作数排序优先级隔离（`src/arch/riscv/isa/operands.isa`）**：
   ```python
   # 排序优先级 20..25，确保 IntReg 永远占据 src/dest 索引 0..1，SrReg 排在后面！
   'SrRd':  SrReg('ud', 'RD',  None, 20),
   'SrRs1': SrReg('ud', 'RS1', None, 21),
   'SrRs2': SrReg('ud', 'RS2', None, 22),
   ```
2. **构建期自动清零模板 `cdAutoClearSr()`（`src/arch/riscv/isa/formats/basic.isa`）**：
   - 对指针算术指令（`addi`、`add`、`sub`、`c_mv`、`c_addi4spn` 等），在 `decoder.isa` 显式写入传播逻辑：
     - `addi`：`SrRd = SrRs1;`（如 Demo `0x1008: addi s1, s0, 16`，自动将 `s0` 的 `OID=0x1A3` 传给 `s1`！）
     - `add`：`SrRd = cdPropagateAdd(SrRs1, SrRs2);`（一端 `V=1` 且另一端 `V=0` 才传播，否则清零！）
     - `sub`：`SrRd = cdPropagateSub(SrRs1, SrRs2);`（仅 `指针 - 整数` 传播，`指针 - 指针` 清零！）
   - 对其他所有写通用寄存器的指令（`mul/div/xor/ld/lw/lui/...`），`cdAutoClearSr()` 自动扫描语义代码中的 `Rd =` 赋值，自动追加 `SrRd = 0;`，**100% 消除人工遗漏风险**！

### 2.3 CSR-Free `CALLEESAVE` / `CALLEERESTORE` 宏指令裂解
**为什么必须做到 CSR-Free（不用控制状态寄存器存 V-bitmap）？**
在 O3CPU 中，读写普通 CSR 往往需要 `IsSerializeAfter`（等流水线排空），会彻底毁掉乱序并行度。我们用**重命名的微寄存器 `Ureg0`** + **微操作折叠**完美绕开 CSR（`src/arch/riscv/insts/crypdom.cc`）：

1. **`CrypDomCalleeSaveMacro`（以 Demo `0x1000: calleesave 0x12, 0(sp)` 保存 `ra, s0, s1` 为例）**：
   裂解为 **4 条微操作**（`N + 1`）：
   - `u0: CdCsSaveRegMicro(k=0, reg=ra, slot=+8)`：若 `sr_ra.V==1` 则用 `(sp_oid, r=1, FID=4)` 加密存入 `[sp+8]`，否则原样存入；
   - `u1: CdCsSaveRegMicro(k=1, reg=s0, slot=+16)`：同上存入 `[sp+16]`；
   - `u2: CdCsSaveRegMicro(k=2, reg=s1, slot=+24)`：同上存入 `[sp+24]`；
   - `u3: CdVmapStoreMicro(off=+0)`：直接读取 `sr_ra, sr_s0, sr_s1` 的 1-bit `V` 线，**单微操作内折叠打包成 64-bit V-bitmap**，再用 `(sp_oid, r=0, FID=4)` 加密存入 `[sp+0]`！
2. **`CrypDomCalleeRestoreMacro`（以 Demo `0x1018: calleerestore 0x12, 0(sp)` 恢复 `ra, s0, s1` 为例）**：
   裂解为 **4 条微操作**（`1 + N`）：
   - `u0: CdVmapLoadMicro(off=+0)`：从 `[sp+0]` 读取并解密 V-bitmap，**写入可重命名的微寄存器 `Ureg0`**！
   - `u1: CdCsRestoreRegMicro(k=0, reg=ra, slot=+8)`：读 `[sp+8]`，依 `Ureg0` 第 0 位决定是否解密并恢复 `sr_ra`；
   - `u2: CdCsRestoreRegMicro(k=1, reg=s0, slot=+16)`：读 `[sp+16]`，依 `Ureg0` 第 1 位恢复 `s0` 与 `sr_s0`；
   - `u3: CdCsRestoreRegMicro(k=2, reg=s1, slot=+24)`：读 `[sp+24]`，依 `Ureg0` 第 2 位恢复 `s1` 与 `sr_s1`。
   - **基址防覆盖保护**：若基址寄存器 `rs1`（如 `s0/fp`）自己也在恢复集合里，构造器自动记录 `deferred_k`，把恢复 `rs1` 自身的那条微操作挪到最后一条，确保前面所有微操作计算有效地址时基址完好无损！

---

## 第 3 章：Rename 级——零冲刷推测态 `Shadow-RAT` 冻结与 `Ureg0` 提前发射

### 3.1 背景科普：O3CPU 的 `Rename` 阶段在做什么？
`Rename::renameInsts()` 每周期最多处理 8 条译码后的 `DynInst`：
1. 调用 `renameSrcRegs()`：查 `UnifiedRenameMap`，把每个逻辑源操作数换成当前最新的物理寄存器号，再查 `Scoreboard` 看该物理寄存器里的数据算出来了没有——算出来了就调 `inst->markSrcRegReady(src_idx)`；
2. 调用 `renameDestRegs()`：从 `FreeList` 领一个新的空闲物理寄存器，更新 RAT 映射，并把 `{seqNum, 逻辑号, 旧物理号, 新物理号}` 记入 `historyBuffer`；
3. 如果某条指令被误预测冲刷，`Rename::doSquash(squashed_seq_num)` 会逆序回放 `historyBuffer` 撤销映射。

### 3.2 核心机制一：零冲刷推测态 `Shadow-RAT` 冻结（`cdFreezeHist`）
看我们的 Demo 场景 3：`0x1014: switchs ra, t1` 调用未保护的 `libc` 函数 `printf`，返回地址是 `0x1018`。
**如果用串行化实现**：遇到 `switchs` 就暂停前端取指、等 ROB 里几十条指令全提交完再切 CSR；`printf` 返回时又要冲刷一次！

**我们的零冲刷推测方案（`src/cpu/o3/rename.hh/.cc`）**：
在 `Rename` 中为每个线程增加极轻量的状态（**仅 2 个 bool + 1 个 64-bit 地址 + 1 个小历史链表**）：

```cpp
// src/cpu/o3/rename.hh (真实代码)
struct CrypDomFreezeHistory {
    InstSeqNum instSeqNum;  // 触发状态切换的指令序列号
    bool prevFrozen;        // 切换前的冻结状态
    Addr prevExitPc;        // 切换前的退出返回地址
};
std::list<CrypDomFreezeHistory> cdFreezeHist[MaxThreads];
bool cdSpecUser[MaxThreads];       // 当前是否处于启用 CrypDom 的 U-mode
bool cdSpecFrozen[MaxThreads];     // 推测状态：当前是否在 SWITCHS 冻结期？
Addr cdSpecExitPc[MaxThreads];     // 推测状态：预期触发解冻的返回 PC (如 0x1018)
bool cdSpecNeedsResync[MaxThreads];// Squash/特权切换后是否需从 CSR 重新同步
```

**逐行追踪 Demo 场景 3 在 `Rename` 级的状态变化**：

```mermaid
sequenceDiagram
    participant RN as Rename 级 (cdSpecFrozen / cdSpecExitPc)
    participant RAT as CCReg RAT (31 个受保护 ShadowReg)
    participant FH as cdFreezeHist 历史栈

    Note over RN,RAT: 1. 0x1014: switchs ra, t1 进入 Rename (seq=42)
    RN->>FH: push_front({seq=42, prevFrozen=false, prevExitPc=0})
    RN->>RN: 置 cdSpecFrozen = true, cdSpecExitPc = 0x1018
    Note over RN,RAT: 2. libc printf 内部数百条指令进入 Rename
    RN->>RN: inst->cdSpecActive = false
    RN-->>RAT: renameSrc/DestRegs 把 CCReg 映射为无效 RegId()！
    Note over RAT: 原域 31 个物理 ShadowReg 原封不动停留在 PRF 中！零拷贝、零冲刷！
    Note over RN,RAT: 3. 若 printf 内某分支误预测 Squash(seq=100 > 42)
    RN->>FH: seq=42 <= 100 保留，继续保持冻结态！
    Note over RN,RAT: 4. 若 switchs 自身在错误路径上被 Squash(seq=40 < 42)
    RN->>FH: pop_front(seq=42) -> 精准恢复 cdSpecFrozen=false！
    Note over RN,RAT: 5. printf 执行 ret 跳回 PC = 0x1018 (seq=250)
    RN->>RN: 命中 inst.PC == cdSpecExitPc (0x1018)！
    RN->>FH: push_front({seq=250, prevFrozen=true, prevExitPc=0x1018})
    RN->>RN: 置 cdSpecFrozen = false, cdSpecExitPc = 0 -> 立刻恢复正常重命名！
```

核心拦截代码在 `renameSrcRegs` 和 `renameDestRegs` 中**各只需 3 行**：
```cpp
// src/cpu/o3/rename.cc (真实代码)
RegId flat_reg = src_reg.flatten(*isa);
if (!inst->cdSpecActive && flat_reg.is(CCRegClass)) {
    flat_reg = RegId(); // 冻结期屏蔽一切 CCReg 读写，既不产生依赖也不覆写 RAT！
}
```

### 3.3 核心机制二：`CalleeRestoreMacro` 去阻塞提前发射
看 Demo 场景 4：`0x1018: calleerestore 0x12, 0(sp)` 裂解出的 4 条微操作同时进入 `Rename`：
- `u0 (CdVmapLoadMicro)` 写物理寄存器 `P_ureg0`（此时 `Scoreboard[P_ureg0] == false`，数据要等 L1D + 3 周期 QARMA 回来才就绪）；
- `u1..u3 (CdCsRestoreRegMicro)` 的源操作数是 `src[0]=sp`, `src[1]=P_ureg0`, `src[2]=sr_sp`。

如果按标准 O3CPU 规则，`u1..u3` 会因为 `Scoreboard[P_ureg0] == false` 被死死锁在发射队列 IQ 里 6~7 个周期，等 `u0` 完全解密完才能开始去 L1D 读 `ra, s0, s1`！

但我们洞悉了一个微架构事实：**`u1..u3` 在 AGU 算地址和向 L1D 发起读请求时，根本用不到 `P_ureg0`！** 只有等 8 字节数据从 L1D 回来准备执行 `completeAcc()` 解密那一瞬间，才需要看 `P_ureg0` 的第 `k` 位！

于是 `Rename::renameSrcRegs` 里加上这 2 行“提前放行”代码：
```cpp
// src/cpu/o3/rename.cc (真实代码)
if (scoreboard->getReg(renamed_reg) ||
    (inst->staticInst->isCrypDomRestoreReg() && src_idx == 1)) {
    inst->markSrcRegReady(src_idx); // 对 Ureg0 (src_idx==1) 先放行进 IQ 提前读 L1D！
}
```
安全性怎么保证？如果 `u1` 从 L1D 回来得太快、`P_ureg0` 还没写回怎么办？我们在下一章 **LSQUnit** 中用 `crypdomVmapReady()` 做闭环同步！

---

## 第 4 章：LSQ 级——Tweak-Checked STLF 与全流水线解密单元

### 4.1 背景科普：什么是 LQ/SQ、STLF、Split-Phase 访存与事件驱动模拟？
在现代乱序核中，内存访问是决定性能的命脉：
- **Store Queue（SQ，32 项）**：乱序执行的 Store 指令在提交前不能真正写入 L1D 缓存（万一前面分支预测错了就污染内存了！），所以先把 `(地址, 数据)` 暂存在 SQ 中，直到 Commit 才写回缓存。
- **Store-to-Load Forwarding（STLF，存储到加载前递）**：一条年轻的 Load 执行 `LSQUnit::read()` 时，硬件会同时拿它的地址去比对 SQ 里所有比它老的 Store。如果命中同地址的 Store，根本不用去 L1D 缓存读，**1 周期直接把 SQ 里的数据前递给 Load**！
- **Split-Phase 访存（两阶段执行）**：gem5 O3CPU 把每条 Load 拆成两步：
  1. `initiateAcc()`：算地址 → 调 `LSQUnit::read()`（若命中 STLF 直接调度写回；否则发 `Packet` 给 L1D 缓存）；
  2. `completeAcc(pkt)`：几拍后 L1D 返回 `Packet` 触发 `LSQUnit::completeDataAccess()`，把数据交给指令完成写回。
- **EventQueue（事件队列）与 `WritebackEvent`**：gem5 是离散事件驱动模拟器。如果想模拟“数据从 L1D 回来后，还要再经过 `cd_delay` 周期的硬件流水线解密才能写回寄存器堆”，只需创建一个 `WritebackEvent`，通过 `cpu->schedule(wb, cpu->clockEdge(cd_delay))` 挂在 `cd_delay` 拍之后的时钟沿上即可！

### 4.2 零额外 SRAM 哲学：为什么不需要片上专有 Cache？
我们最初也曾探索过在 LSU 旁增加专有片上缓存（如 3.5 KiB `FrameCache` 或 320 B 16 项 LIFO `Vmap Stack`），但最终发现：**只要结合编译器优化（单遍 `calloc→malloc`、`ra-only`、Post-RA 调度）+ O3CPU 自身的 32 项 SQ Tweak-Checked STLF + `Ureg0` 去阻塞发射，完全不需要增加任何 1 字节的片上专有 SRAM Cache**，就能把 16 项宏基准的 3-cycle 几何平均开销压到 **`+4.07%`**（SPEC CPU2006 **`+3.50%`**）！不仅硬件面积极小，还彻底避免了片上 Cache 一致性与侧信道审计复杂度。

### 4.3 核心数据结构：SQ 每项扩展极轻量 `CrypDomTweakTag`
在 `src/cpu/static_inst.hh` 中定义 Tweak 校验标签，并在 `LSQUnit::SQEntry`（32 项）中各存一份（总硬件开销约 32 × 5 字节 ≈ 160 字节组合比较触发器，零 SRAM）：

```cpp
// src/cpu/static_inst.hh (真实代码)
struct CrypDomTweakTag {
    bool     active = false; // true = CrypDom 加密存储; false = 普通明文存储
    uint8_t  r      = 0;     // 角色位: 1=指针(sf.c), 0=数据(sf.d)
    uint8_t  fid    = 0;     // 3-bit Field-ID (0..7)
    uint8_t  priv   = 0;     // 特权级 (0 = U-mode)
    uint32_t oid    = 0;     // 25-bit 基址对象 OID

    bool operator==(const CrypDomTweakTag &o) const {
        return active == o.active && r == o.r && fid == o.fid &&
               priv == o.priv && oid == o.oid;
    }
};
```

当 Store 执行 `LSQUnit::write()` 把数据写进 SQ 时，顺便记下它的密码学身份证：
```cpp
// src/cpu/o3/lsq_unit.cc (真实代码)
CrypDomTweakTag stag;
const DynInstPtr &store_inst = storeQueue[store_idx].instruction();
if (store_inst->staticInst->isCrypDomStore())
    store_inst->staticInst->getCrypDomStoreTweak(store_inst.get(), stag);
storeQueue[store_idx].cdTweak() = stag;
```

### 4.4 核心算法一：Tweak-Checked STLF 决策流（`LSQUnit::read()`）
当一条 `CrypDomLoad` 命中 SQ 前递路径时，严格执行以下密码学等价判定（无任何旁路特例！）：

```mermaid
flowchart TD
    ST["Load 命中 SQ 前递 (LSQUnit::read)"] --> Q0{"是 CrypDomLoad 吗?"}
    Q0 -->|否| NORM["普通 1-cycle 前递"]
    Q0 -->|是| Q1{"crypdomVmapReady(load) == true?\n(若为 CalleeRestore 微操作, 检查 Ureg0 记分牌)"}
    Q1 -->|否| WAIT["构造 WritebackEvent(cdVmapWait=true, cdStlf=true)\n挂到 +1 cycle 轮询等待 Ureg0 就绪"]
    Q1 -->|是| Q2["计算 Load 期望的 ltag\n比对 exact8B 且 store.cdTweak == ltag"]
    Q2 -->|"ltag.active && 精确8B && Tweak 完全一致"| HIT["Tweak-Checked STLF 命中!\n++crypdomStlfHits\n0 周期 QARMA 解密，1 周期直接写回明文!"]
    Q2 -->|"失配 (普通Store覆盖 / OID错 / FID错 / r错 / 非8B)"| Q3{"priv == 0 (U-mode)?"}
    Q3 -->|是| FLT["++crypdomStlfFaults\n立刻返回 makeCrypDomStlfFault!\n(提交期精准触发 CAUSE_CRYPDOM_FAULT)"]
    Q3 -->|否 S/M-mode| DEC["走全流水线 QARMA 延迟解密"]
```

**为什么这样既安全又快？**
- **安全等价性证明**：如果 Store 写入的密文是 `C = QARMA_Enc(P, T_store)`，而 Load 期望用 `T_load` 解密：
  - 当且仅当地址完全重叠（8B 对齐）且 `T_store == T_load` 时，数学上 `QARMA_Dec(C, T_load) ≡ P` 恒成立，前递明文与先加密再解密完全等价！
  - 一旦 `T_store != T_load`（比如攻击者先用普通 `sd` 覆写了指针槽，或者用 `FID=1` 去读 `FID=2` 的槽），前递路径直接在 U-mode 报错，防止任何信息泄露或非法绕过！
- **惊人收益**：实测 `403.gcc 3c` 单次运行中，STLF 安全命中了 **`7,390,094` 次**（每次省下整整 3 个解密周期！），同时正确抑制了 `3,760` 次错误分支路径上的推测性失配而未产生任何误报！

### 4.5 核心算法二：全流水线化 QARMAv2 解密单元（`crypdomDecryptDelay`）
当 CrypDom Load 未命中 SQ、从 L1D/L2 返回密文时，我们精确建模一个**单发射、全流水线化（启动间隔 `II = 1`，流水深度 `dec_lat = 0/1/2/3` 周期）**的 QARMAv2-64 硬件解密流水线：

```cpp
// src/cpu/o3/lsq_unit.cc (真实代码)
Cycles LSQUnit::crypdomDecryptDelay(const DynInstPtr &inst) {
    if (!inst->staticInst->crypdomLoadNeedsDecrypt(inst.get()))
        return Cycles(0); // 例如 CalleeRestore 中 V-bitmap 对应位为 0 的普通寄存器！
    Cycles dec_lat = cpu->tcBase(lsqID)->getIsaPtr()->crypdomDecLatency();
    if (dec_lat == Cycles(0))
        return Cycles(0);
    Cycles now = cpu->curCycle();
    // 流水线带宽仲裁：每拍最多接收 1 条新解密请求，多条背靠背到达自动排队错开 1 拍
    Cycles start_cycle = std::max(now, crypdomDecryptNextIssueCycle);
    Cycles ready_cycle = start_cycle + dec_lat;
    crypdomDecryptNextIssueCycle = start_cycle + Cycles(1);
    return ready_cycle - now;
}
```

### 4.6 核心算法三：`Ureg0` 记分牌闭环同步（`WritebackEvent::process`）
第 3.3 节我们把 `CdCsRestoreRegMicro` 提前放行进 IQ 读取 L1D 了。当它从 L1D（或 SQ）拿到数据后，在 `completeDataAccess()` 和 `WritebackEvent::process()` 中检查：
```cpp
// src/cpu/o3/lsq_unit.cc (真实代码)
bool LSQUnit::crypdomVmapReady(const DynInstPtr &inst) const {
    if (!inst->staticInst->isCrypDomRestoreReg())
        return true;
    return cpu->isPhysRegReady(inst->renamedSrcIdx(1)); // 直接查 O3CPU 物理寄存器记分牌！
}
```
- 如果 `Ureg0` 还没回来：把已经取到的 8 字节数据暂存在 `WritebackEvent(cdVmapWait=true)` 上，每隔 1 周期检查一次记分牌（如果中途被 Squash 直接丢弃，不占资源）；
- 一旦 `Ureg0` 写回就绪：立刻检查 `Ureg0` 第 `k` 位——如果该寄存器原本没加密（`V=0`），`crypdomDecryptDelay` 返回 `0`，**当拍立刻写回**；如果加密了（`V=1`），命中 STLF 则校验通过后 **0 延迟写回**，未命中则按 `II=1` 满吞吐滑入 QARMA 流水线！

---

## 第 5 章：Commit 级与精确异常 / RAS / 特权级切换

**涉及文件**：`src/cpu/o3/commit.cc`、`src/arch/riscv/isa.cc`、`src/arch/riscv/faults.cc/.hh`

乱序核最难写对的地方往往不在主路径，而在**异常、中断、误预测和特权级切换的边界条件**。我们在 O3CPU 提交阶段处理了 3 个极其隐蔽的硬件边界问题：

1. **防自冲刷保护（`src/cpu/o3/commit.cc`）**：
   当修改 CrypDom CSR 的指令到达 ROB 头部提交并调用 `head_inst->updateMiscRegs()` 同步架构态 `CCReg` 时，gem5 默认的 `ThreadContext` 写回可能触发一次多余的 TC Squash。我们在 `Commit::commitInsts()` 中短暂屏蔽该冲刷：
   ```cpp
   // src/cpu/o3/commit.cc (真实代码)
   bool prev_no_squash = thread[tid]->noSquashFromTC;
   thread[tid]->noSquashFromTC = true;
   head_inst->updateMiscRegs();
   thread[tid]->noSquashFromTC = prev_no_squash;
   ```
2. **保护返回地址栈 RAS（`CrypDomSwitchReturnFault`）**：
   当外部 `libc` 执行 `ret` 返回到受保护域的 `exit_pc` 时，在 `decoder.isa` 中通过 `xc->crypdomIsExitTarget(target)` 识别退出点，同时在触发架构态解冻前确保先更新 `NPC = target`，防止 O3CPU 前端分支预测器的 16 项 RAS 栈被误弹两次导致后续所有函数返回预测全错！
3. **特权级切换强制重同步（`mret` / `sret` + `cdSpecNeedsResync`）**：
   操作系统从 S-mode/M-mode 执行 `sret`/`mret` 返回用户态时，可能已经切换了进程（`CDCSR.EN`、`SKEY` 和 31 个 `ShadowReg` 全部换成了另一个进程的！）。通过给 `sret`/`mret` 标记 `IsSquashAfter`，并在 `Rename::checkSignalsAndUpdate()` 中置位 `cdSpecNeedsResync[tid] = true`，保证回到用户态后的第一条指令在 `Rename` 级就从权威架构态重新拉取 `CDCSR.EN` 和冻结状态。

---

## 第 6 章：Running Demo 逐周期微架构全流程实战追踪

现在，把第 0 章的 **Running Assembly Demo** 放进 1.0 GHz 8-wide O3CPU（3-cycle QARMA 解密延迟）里，按时间轴亲眼看每一拍硬件内部发生了什么！

### 6.1 场景 1 & 2：`setoid → addi → sf.c → lf.c`（ShadowReg 传播 + STLF 0 周期命中）

| 周期 | `0x1004: setoid s0,a0` | `0x1008: addi s1,s0,16` | `0x100c: sf.c a1,0(s1),2` | `0x1010: lf.c t0,0(s1),2` | 关键硬件状态表变化 |
| :---: | :--- | :--- | :--- | :--- | :--- |
| **T1** | `RN`: 分配 `P_sr_s0` | `RN`: 读 `P_sr_s0`→写 `P_sr_s1` | `RN`: 读 `P_s1,P_sr_s1,P_a1,P_sr_a1` | `RN`: 读 `P_s1,P_sr_s1`→写 `P_t0,P_sr_t0` | **RAT (`CCRegClass`)**：4 条指令 1 拍全部完成重命名，建立精确真依赖链！ |
| **T2** | `EX`: 生成随机 `OID=0x1A3`, 写 `P_sr_s0=(V=1,0x1A3)` | IQ 等待 `P_sr_s0` | IQ 等待 `s1` | IQ 等待 `s1` | `Scoreboard[P_sr_s0] = Ready`，唤醒 `addi` |
| **T3** | `CM`: 提交 | `EX`: 算 `s1=s0+16`, 自动传播 `P_sr_s1=(V=1,0x1A3)` | IQ 等待 `s1` | IQ 等待 `s1` | `Scoreboard[P_s1, P_sr_s1] = Ready`，同时唤醒 `sf.c` 和 `lf.c`！ |
| **T4** | — | `CM`: 提交 | `AGU/LSQ::write`: 写 `SQ[5].data` 与 `SQ[5]._cdTweak={1,r=1,fid=2,0x1A3}` | `AGU`: 算出 `EA = s0+16` | **`SQ[5]._cdTweak`** 记录完毕 |
| **T5** | — | — | 等待提交写回 L1D | `LSQ::read`: **命中 `SQ[5]`！** 校验 `exact8B && SQ[5]._cdTweak == ltag` **通过！** 立即 `WB`！ | `++crypdomStlfHits`！**0 周期 QARMA 解密，1 周期拿到明文指针和 `sr_t0`！** |

> **如果 `0x1010` 换成攻击指令 `lf.c t0, 0(s1), 1`（用 `FID=1` 盗读 `FID=2` 的槽位）**：
> 在 **T5**，`LSQ::read` 发现 `SQ[5]._cdTweak.fid (2) != ltag.fid (1)` 且 `priv == 0`，**当拍直接返回 `CrypDomFault` 并记录 `++crypdomStlfFaults`**！若在正确执行路径上，T6 到达 ROB 头部时精准触发 `CAUSE_CRYPDOM_FAULT (24)` 终止攻击；若在误预测分支上，随 Squash 静默清除、零误报！

### 6.2 场景 4：`0x1018: calleerestore 0x12, 0(sp)`（`Ureg0` 去阻塞 + 全流水线重叠）

假设函数返回时，该栈帧已不在 SQ 中（全部需从 2-cycle L1D 缓存读取），且恢复的 3 个寄存器里 `ra` 和 `s0` 携带指针（`V=1`）、`s1` 装的是普通整数（`V=0`）。看 **4 条微操作**如何把原本串行 `18+` 周期压到 **10 周期**：

| 微操作 | T1 | T2 | T3 | T4 | T5 | T6 | T7 | T8 | T9 | T10 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`u0: VmapLoad [sp+0]→Ureg0`** | `RN` | `IQ` | `AGU` | `L1D` | `D1` | `D2` | `D3` | **`WB`** *(Ureg0就绪!)* | `CM` | — |
| **`u1: Restore ra [sp+8] (V=1)`** | `RN*` | `IQ` | `AGU` | `L1D` | `wait` | `wait` | `wait` | `D1` | `D2` | `D3/WB` |
| **`u2: Restore s0 [sp+16] (V=1)`** | `RN*` | `IQ` | `AGU` | `L1D` | `wait` | `wait` | `wait` | *(排队)* | `D1` | `D2`→T11 `D3/WB` |
| **`u3: Restore s1 [sp+24] (V=0)`** | `RN*` | `IQ` | `AGU` | `L1D` | `wait` | `wait` | `wait` | **`WB (0c!)`** | *(已完)* | — |

**亮点一眼看穿**：
1. **T1–T4（`RN*` 提前放行）**：`u1, u2, u3` 没有傻等 `Ureg0`，而是跟 `u0` 并行完成了地址计算和 L1D 缓存读取！
2. **T5–T7（`cdVmapWait` 挂起）**：`u1..u3` 的密文已拿到，挂在 `WritebackEvent` 上静静等待记分牌上的 `P_ureg0`；
3. **T8（`Ureg0` 写回瞬间大爆发）**：
   - `u3 (s1)` 查 `Ureg0` 发现 `V=0` → **0 周期解密，T8 当拍立刻写回完成！**
   - `u1 (ra)` 与 `u2 (s0)` 查 `Ureg0` 发现 `V=1` → 以 **`II = 1` 每周期 1 条**背靠背滑入 QARMA 流水线（`u1` 在 T8 启动、`u2` 在 T9 启动），吞吐率拉满！

---

## 第 7 章：gem5 O3CPU 全套微架构改动速查表

| 流水线阶段 | 改动文件 | 核心数据结构 / 函数 | 额外 SRAM | 核心工程价值 |
| :--- | :--- | :--- | :---: | :--- |
| **体系结构状态** | `arch/riscv/crypdom.hh`, `qarmav2.hh`, `regs/misc.hh` | `CCRegClass[0..32]`（`sr0..sr31, sr_ureg0`）、Sv39 高 25 位原地打包 | `0 B` | 零内存膨胀承载 25-bit OID；白嫖 O3CPU 全套重命名与回滚机制 |
| **译码与微码** | `operands.isa`, `basic.isa`, `decoder.isa`, `insts/crypdom.cc` | `SrReg`(优先级 20..25)、`cdAutoClearSr`、`CalleeSave/RestoreMacro` | `0 B` | 自动防漏清零 `ShadowReg`；CSR-Free 宏指令裂解与 V-bitmap 折叠 |
| **Rename** | `o3/rename.hh/.cc`, `o3/dyn_inst.hh`, `o3/cpu.hh` | `cdFreezeHist`、`cdSpecActive`、`Ureg0` 放行规则 | `0 B` | 零冲刷 `SWITCHS` 域冻结与误预测精准回滚；`CalleeRestore` 提前读 L1D |
| **LSQ & 解密** | `o3/lsq_unit.hh/.cc`, `static_inst.hh` | `SQEntry::_cdTweak`、`crypdomDecryptDelay`、`crypdomVmapReady` | `0 B` | Tweak-Checked STLF 0 周期安全前递（`gcc` 命中 739 万次）；全流水线 `II=1` 解密 |
| **Commit & 异常** | `o3/commit.cc`, `arch/riscv/isa.cc`, `faults.cc` | `noSquashFromTC`、`NPC=target`、`IsSquashAfter` | `0 B` | 架构态无误冲刷同步、防止 RAS 污染、特权切换后精确重同步 |
