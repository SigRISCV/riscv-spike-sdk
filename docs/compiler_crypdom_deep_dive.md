# CrypDom 编译器全栈改造代码级深度教程（Clang + LLVM + LLD）

> **面向读者**：学过大学本科《编译原理》（词法/语法分析、抽象语法树 AST、三地址码/IR、数据流分析、寄存器分配、代码生成、链接重定位），但不熟悉 LLVM/Clang 内部工程架构的同学。
> **阅读方式**：本文在介绍每一个改造模块前，都会先用大白话科普该模块在标准 LLVM 里的背景与职责，再结合一个**从头演进到尾的真实 C 代码 Demo**，展示它在每个阶段的数据结构、核心算法、真实源码片段与中间代码形态。文中所有文件名、函数名、数据结构与代码片段均直接取自 `repo/llvm-project`（`crypdom` 分支，`88` 个改动文件，净增 `7,500 LoC`）。

---

## 第 0 章：全景热身与贯穿全文的 Running Demo

### 0.1 硬件给了编译器什么“积木”？

在动手改编译器之前，先花 1 分钟明确 CrypDom 硬件（RISC-V `xcrypdom0p1` 扩展）到底长什么样：
1. **每个通用寄存器旁边有一条“影子轨道”**：RISC-V 有 31 个可用通用寄存器 `x1..x31`。硬件为每个寄存器配了一个软件不可直接读写的 26-bit **ShadowReg**（`1-bit V` 有效位 + `25-bit OID` 对象域标识）。当你用 `addi a1, a0, 16` 做指针加偏移时，硬件自动把 `a0` 的 ShadowReg 传给 `a1`；当你算普通整数 `mul`/`xor` 时，硬件自动清零目的寄存器的 ShadowReg。
2. **内存中所有受保护指针与 `__rand` 数据一律以 QARMAv2-64 密文存储**：
   - 加解密密钥由进程主密钥 `SKEY` 和 4 元组 **Tweak `(VA, OID, r, FID)`** 决定：
     - `VA`（39-bit）：该内存槽的虚拟地址（防止跨位置重放密文）；
     - `OID`（25-bit）：基址寄存器 `rs1` 的 ShadowReg 中携带的对象域 ID（防止跨对象越界）；
     - `r`（1-bit）：角色位，`r=1` 表示指针（Capability），`r=0` 表示受保护数据（Data）；
     - `FID`（3-bit，`0..7`）：字段类别/域编号（防止同对象内不同字段越界伪造）。
   - 对于指针（`r=1`），硬件把指针自身指向的目标 `OID`（25 bit）打包进 Sv39 虚拟地址高 25 位（`bits[63:39]`）一起加密；所以**1 个加密指针依然只占 64 bit（8 字节），内存布局与普通 C 程序完全兼容**！
   - 即使是 `NULL`（全 0 指针），在内存中也同样经过 QARMAv2-64 加密存储，读取时再解密还原为 `0`。
3. **新增的核心机器指令**：
   - `lf.c rd, off(rs1), fid` / `sf.c rs2, off(rs1), fid`：加解密读取/写入**指针**（`r=1`）。
   - `lf.d rd, off(rs1), fid` / `sf.d rs2, off(rs1), fid`：加解密读取/写入 **`__rand` 敏感数据**（`r=0`）。
   - `setoid rd, rs1`：为刚分配的对象（栈帧、局部结构体、堆块）签发一个全新的随机 25-bit `OID` 存入 `rd` 的 ShadowReg。
   - `rstoid rd, rs1`：清除 `rd` 的 ShadowReg（脱敏为普通原始指针）。
   - `calleesave seq, off(sp)` / `calleerestore seq, off(sp)`：单指令自动保存/恢复被调用者寄存器（`ra, s0..s11`）及其有效性位图。
   - `switchs rd, rs1`：调用未保护外部库（如 `libc`）时冻结当前域的 ShadowReg，返回时自动解冻。

---

### 0.2 贯穿全文的 Running Demo（`demo.c`）

为了让你直观看到“一段真实的 C 代码是如何一步步被编译器改头换面的”，后文所有章节都会追踪下面这段不到 35 行的 C 代码：

```c
// demo.c —— 涵盖：普通字段、__rand 敏感数据、数据指针、函数指针、全局变量、
//           calloc 分配、结构体 memcpy、循环访存、间接函数调用、外部 libc 调用
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

struct Task {
    int id;                          // 偏移 +0  (4B): 普通整数，不加密
                                     // 偏移 +4  (4B): 结构体对齐填充
    __rand uint64_t token;           // 偏移 +8  (8B): 敏感数据 -> r=0, FID=0 (lf.d/sf.d)
    struct Task *next;               // 偏移 +16 (8B): 数据指针 -> r=1, FID=2 (lf.c/sf.c)
    int (*cb)(struct Task *);        // 偏移 +24 (8B): 函数指针 -> r=1, FID=1 (lf.c/sf.c)
};                                   // sizeof(struct Task) == 32

int g_done_count = 0;                // 普通纯数据全局变量 -> 走普通 PC-relative，不走 GOT！
struct Task *g_head = NULL;          // 全局受保护指针 -> 进入 .crypdom_meta + .crypdom_got！

__attribute__((noinline))
int run_list(struct Task *head, int limit) {
    struct Task tmp;                 // 局部结构体，传地址给 memcpy（逃逸！）
    struct Task *p = head;           // 局部指针变量（不逃逸，会被 Mem2Reg 消灭！）
    int sum = 0;

    for (int i = 0; i < limit && p != NULL; i++) {
        memcpy(&tmp, p, sizeof(struct Task));   // 结构体拷贝 -> 字段级拆解！
        sum += tmp.id + (int)(tmp.token & 0xFF);
        if (tmp.cb)
            sum += tmp.cb(p);                   // 间接调用受保护函数指针
        p = p->next;                            // 链式指针解引用 -> Post-RA 提前调度目标！
    }
    g_done_count += sum;                        // 写普通全局变量
    printf("sum=%d\n", sum);                    // 跨域调用 libc -> SWITCHS！
    return sum;
}

struct Task *alloc_tasks(size_t n) {
    return (struct Task *)calloc(n, sizeof(struct Task)); // 分配并加密初始化受保护槽位！
}
```

### 0.3 编译器全景管线与“信息接力图”

本科《编译原理》告诉我们，编译器分为前端（Frontend）、中端（Middle-end / Optimizer）、后端（Backend）和链接器（Linker）。在 CrypDom 中，最棘手的问题是**语义鸿沟**：
- **前端（Clang AST）**知道 `p->next` 是 `struct Task *`（数据指针）、`tmp.cb` 是函数指针、`tmp.token` 有 `__rand` 注解、`tmp.id` 是普通 `int`。
- **中端（LLVM IR）**采用**不透明指针（Opaque Pointer `ptr`）**，不再区分 `int*` 还是 `struct Task**`！
- **后端（MachineIR）**只有 64 位寄存器 `%0, %1, ...` 和虚拟栈槽，连什么是“指针”什么是“整数”都分不清！

因此，我们设计了一条**严丝合缝的“信息接力链”**，确保前端的每一个安全语义都精准传递到最终机器码与 ELF 文件中：

```mermaid
flowchart TB
    subgraph FE["阶段 1-2：Clang 前端与 IR 生成"]
        S1["demo.c (C 源码)"] --> S2["Parse / Sema / AST\n识别 __raw / __rand\n(CrypDomUtils.h)"]
        S2 --> S3["Clang CodeGen (CGCrypDom.cpp)\n① 给 load/store 贴 !crypdom !{r, fid}\n② 展开 memcpy / memset / calloc\n③ 收集全局对象写入 .crypdom_meta"]
    end

    subgraph ME["阶段 3-4：LLVM 中端两阶段 Lowering + 标准 -O2"]
        S3 --> S4["PipelineStart:\n① CrypDomPromotePass (Mem2Reg)\n   消除不逃逸局部指针的内存访存\n② RISCVCrypDomEarlyLowerPass\n   !crypdom -> @llvm.riscv.crypdom.lf_*/sf_*"]
        S4 --> S5["标准 LLVM -O2 优化管线\nSROA / GVN / LICM / DSE / Inliner\n(借由 IntrArgMemOnly + MemoryLocation\n+ InlineCost 保持全速优化!)"]
        S5 --> S6["OptimizerLast:\n① RISCVCrypDomLateLowerPass\n   插 setoid / 选性 .crypdom_got\n② CrypDomEarlyCSEPass (MemorySSA)\n③ CodeGenPrepare: SinkGEP + SinkSetOid"]
    end

    subgraph BE["阶段 5-7：RISC-V 后端与机器码生成"]
        S6 --> S7["SelectionDAG 指令选择 + FoldMemOffset\n生成 CD_LF_C/D, CD_SF_C/D\n把 8B 对齐偏移折叠进 12-bit 立即数"]
        S7 --> S8["Pre-RA: RISCVCrypDomVRegClassifier\n3态单调格 {PlainData, RandData, DomPtr}\n+ 反向传递指针需求推断"]
        S8 --> S9["寄存器分配 (RA) + FrameLowering\n按分类执行 ptr-only 栈溢出加密\n序言三档: 叶跳过 / ra-only / calleesave"]
        S9 --> S10["Pre-Emit:\n① RISCVCrypDomMIRVerifier (正确性校验)\n② RISCVCrypDomPostRASched (提前 lf 隐藏延迟)"]
    end

    subgraph LN["阶段 8：链接与加载"]
        S10 --> S11["LLD (CrypDomSection.cpp)\n合并 .crypdom_meta -> PT_CRYPDOM_META\n去重 COMDAT .crypdom_got"]
        S11 --> S12["FreeBSD rtld-elf 启动加载\n原地加密全局数据与 GOT 槽位"]
    end
```

---

## 第 1 章：前端改造（Clang Parse / Sema / AST）

### 1.1 背景科普：Clang 前端是干什么的？
在本科《编译原理》里，前端包含三步：
1. **词法分析（Lexer）与语法分析（Parser）**：把字符流 `struct Task *next;` 变成语法结构；
2. **语义分析（Sema）**：检查类型是否合法、把属性挂载到类型或变量声明上，构建完整的**抽象语法树（AST）**；
3. **AST 类型系统（`QualType`）**：Clang 中每个表达式和变量都有一个 `QualType`（带限定符的类型），结构体还有 `ASTRecordLayout`（精确记录每个字段的字节偏移和对齐）。

### 1.2 我们改了什么？（核心数据结构与分类算法）
**涉及文件**：`clang/include/clang/Basic/Attr.td`、`clang/include/clang/AST/CrypDomUtils.h`、`clang/lib/Parse/ParseDecl.cpp`、`clang/lib/Sema/SemaType.cpp`、`clang/lib/Frontend/InitPreprocessor.cpp`。

1. **新增关键字与属性**：
   - 在 `Attr.td` 注册了 `CrypDomRaw`（`__raw`）和 `CrypDomRand`（`__rand`）两个类型/声明属性；
   - `InitPreprocessor.cpp` 在开启 `-mcrypdom` 时自动注入 `#define __CRYPDOM__ 1`，并把 `__raw` / `__rand` 映射为对应属性。
2. **核心分类规则（`CGCrypDom.cpp::classifyScalar`）**：
   前端每当遇到一个标量访问或结构体字段，都会调用下面的核心函数决定“是否加密、角色位 `FormR` 是多少、字段编号 `FID` 是多少”：

```cpp
// clang/lib/CodeGen/CGCrypDom.cpp (真实代码)
bool classifyScalar(CodeGenModule &CGM, QualType Ty, const Decl *D,
                    unsigned FieldIdxHint, uint32_t &FormR, uint32_t &FID) {
  const ASTContext &Ctx = CGM.getContext();
  llvm::StringRef FidMode = CGM.getCodeGenOpts().CrypDomFidMode;
  bool ProtectAll64 =
      (CGM.getCodeGenOpts().CrypDomProtectData == "all-64bit");

  if (crypdom::isProtectedPointer(Ty, D)) {
    FormR = 1; // 角色 r=1: 指针（走 lf.c / sf.c）
    uint32_t BaseFID = Ty->isFunctionPointerType() ? crypdom::FID_CP  // 1: 函数指针
                                                   : crypdom::FID_DP; // 2: 数据指针
    if (FidMode == "off")
      FID = 0;
    else if (FidMode == "per-field" && FieldIdxHint > 0)
      FID = ((FieldIdxHint * 3U + BaseFID) & 7U);
    else
      FID = BaseFID;
    return true;
  }

  if (crypdom::isProtectedData(Ctx, Ty, D, ProtectAll64)) {
    FormR = 0; // 角色 r=0: 敏感数据（走 lf.d / sf.d）
    FID = (FidMode == "off") ? 0
        : (FidMode == "per-field" && FieldIdxHint > 0) ? ((FieldIdxHint * 3U) & 7U)
        : crypdom::FID_D; // 0: 加密数据
    return true;
  }

  return false; // 普通标量（如 int / double / __raw），完全不加密！
}
```

### 1.3 Demo 演进（第 1 步）：`struct Task` 的 AST 分类清单
当 Clang 扫描 `demo.c` 中的 `struct Task` 时，`collectProtectedSlots()` 会通过 `ASTRecordLayout` 遍历所有字段并生成一张 `SmallVector<ProtectedSlot, 16>` 清单：

| 字段名 | 字节偏移 | 大小 | C 类型 | `classifyScalar` 结果 | 含义 |
| :--- | :---: | :---: | :--- | :---: | :--- |
| `id` | `+0` | 4B | `int` | `false`（跳过） | 普通数据，走普通 `lw/sw` |
| *(padding)* | `+4` | 4B | — | `false`（跳过） | 结构体对齐空隙 |
| `token` | `+8` | 8B | `__rand uint64_t` | `(FormR=0, FID=0)` | 加密数据，走 `lf.d/sf.d ..., 0` |
| `next` | `+16` | 8B | `struct Task *` | `(FormR=1, FID=2)` | 数据指针，走 `lf.c/sf.c ..., 2` |
| `cb` | `+24` | 8B | `int (*)(struct Task *)` | `(FormR=1, FID=1)` | 函数指针，走 `lf.c/sf.c ..., 1` |

**注意安全隔离效果**：即使攻击者控制了 `id` 往后溢出，或者把 `next` 的密文强行覆盖到 `cb` 上，因为 `next` 用 `FID=2` 加密而 `cb` 用 `FID=1` 解密，硬件解密必然得到随机乱码并触发异常！

---

## 第 2 章：Clang CodeGen——抢救类型信息与类型化内存语义

### 2.1 背景科普：CodeGen 与 LLVM IR 的不透明指针（Opaque `ptr`）
Clang 的 `CodeGen` 模块负责把 AST 翻译成 **LLVM IR**（类似本科课本里的三地址码，采用无限多个虚拟寄存器 `%1, %2, ...`）。
**关键背景**：现代 LLVM（LLVM 15+）全部使用**不透明指针 `ptr`**——无论是 `int *`、`char *` 还是 `struct Task **`，在 LLVM IR 里全写成 `ptr`！也就是说，一旦走出 Clang CodeGen，编译器就再也分不清 `load ptr, ptr %addr` 读的是数据指针还是函数指针，更分不清 `memcpy(dst, src, 32)` 里哪 8 个字节是受保护字段！

因此，**Clang CodeGen 是“抢救 C 类型信息”的唯一黄金窗口**。

### 2.2 四大核心机制（`clang/lib/CodeGen/CGCrypDom.cpp`, 1,401 行）

#### 机制 1：给标量访存贴“身份证”——`!crypdom` 元数据
在 `CGExpr.cpp` 发射完每条标量 `LoadInst`/`StoreInst` 后，立即调用 `decorateCrypDomLoad/Store`：若 `classifyScalar` 返回 `true`，就在指令上附着 LLVM 元数据节点 `!crypdom !{i32 FormR, i32 FID}`：

```cpp
// clang/lib/CodeGen/CGCrypDom.cpp
void attachCrypDomMD(llvm::Instruction *I, uint32_t FormR, uint32_t FID) {
  llvm::LLVMContext &Ctx = I->getContext();
  llvm::Type *I32Ty = llvm::Type::getInt32Ty(Ctx);
  llvm::Metadata *Ops[] = {
      llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(I32Ty, FormR)),
      llvm::ConstantAsMetadata::get(llvm::ConstantInt::get(I32Ty, FID)),
  };
  I->setMetadata("crypdom", llvm::MDNode::get(Ctx, Ops));
}
```

#### 机制 2：字段级结构体拷贝（`emitElementCopy` / `tryEmitCrypDomMemCopy`）
**为什么不能直接调用 libc 的按字节 `memcpy`？**
因为 `p->next` 在地址 `VA_src` 下用 `(VA_src, OID_src, r=1, FID=2)` 加密。如果把这 8 字节密文原封不动字节拷贝到 `tmp.next`（地址 `VA_dst`，对象 `OID_dst`），之后读取 `tmp.next` 时硬件会用 `(VA_dst, OID_dst, r=1, FID=2)` 去解密，tweak 不同，解出来全是乱码！

**为什么这一招彻底解决了老版本“前端标注 → 中端类型恢复 → 插 `memcpy`”的顽疾？**
- **老版本做法（`RISCVTypeRecovery.cpp` + `RISCVSigMemcpyExpand.cpp`）的痛点**：老版本试图先让 Clang 把结构体定义塞进复杂的自定义元数据树，等到 LLVM 中端优化时再写一个庞大的 `TypeRecovery` Pass，顺着 IR 里的 GEP、Bitcast、PHI 逆向“猜”每个 `llvm.memcpy` 的源和目的到底是什么 C 结构体，猜出来再展开。一旦中间经过 `void*` 强转、优化器变换或 `addrspacecast`，类型恢复就极易失败或误判（老版本最后甚至被迫关掉了部分 memcpy 转换）。
- **新版本做法（前端一步拆解 + 中端隔离）**：
  1. **源码里写出来的 `memcpy`/`memmove`/结构体赋值**：根本不等到中端！趁着 Clang CodeGen 里 AST `QualType` 100% 完好无损，当场拆解成“普通间隙字节走 `llvm.memcpy` + 受保护槽位走带 `!crypdom` 的单字段 `load/store`”。彻底告别中端类型恢复！
  2. **那中端 `-O2` 优化器（如 `LoopIdiomRecognize`、`MemCpyOpt`）自己新合成出来的 `llvm.memcpy` / `llvm.memset` 怎么确定类型？** 答案极其干净——**它们根本不可能包含任何受保护字段！** 因为下一章的 `RISCVCrypDomEarlyLowerPass` 跑在 `-O2` **最开头**，早在 `LoopIdiomRecognize` / `MemCpyOpt` 运行前，所有带 `!crypdom` 的 `load/store` 就已经被提前降级成了 `@llvm.riscv.crypdom.lf_*/sf_*` Intrinsic。标准 `-O2` 优化器只认识普通 `load/store`，绝对无法把加密 Intrinsic 循环合并成普通 `llvm.memcpy`/`llvm.memset`。因此，优化器在中端新合成出来的 `memcpy`/`memset` 必然来自纯普通数据循环（如拷贝 `char[]`/`int[]`），直接走普通拷贝 100% 安全正确！

**算法（`emitElementCopy`）与“内联展开 vs 打包辅助函数”的权衡**：
扫描 `Slots` 清单（按 `ByteOffset` 升序排列），用游标 `CurOff` 维护已处理位置：
1. 如果 `S.ByteOffset > CurOff`：说明中间有一段**纯普通间隙字节**（如 `demo.c` 中的偏移 `0..7`：`id` + padding），直接合并发射一条普通 `llvm.memcpy(dst+CurOff, src+CurOff, Gap)`；
2. 对每个受保护槽位 `S`：发射一条带 `!crypdom !{S.FormR, S.FID}` 的 `load`（用源 tweak 解密为明文）+ 一条带相同元数据的 `store`（用目的 tweak 重新加密写入）！
3. 循环结束后若 `ElemSize > CurOff`，把尾部剩余普通字节用普通 `llvm.memcpy` 拷完。

> [!TIP]
> **内联展开 vs 包成辅助函数，到底哪个更划算？（对比老版本阈值策略）**
> 老版本（`RISCVSigMemcpyExpand.cpp`）为每种结构体生成独立的辅助函数（如 `@__sigmemcpy_sig_sig_Task(dst, src, len)`），超出一定尺寸走函数调用、小尺寸再依赖 Inliner 内联；而新版本（`tryEmitCrypDomMemCopy`）改成了**“小常量（`Count <= 4` 且无重叠）直接内联直线展开；大数组 / 动态长度 / `memmove` 原地生成紧凑循环 `cd.mcpy.fwd.body`（不拆辅助函数）”**：
> - **为什么原地内联/小循环在 CrypDom 下更划算？**
>   1. **解锁中端 `SROA` 与 `Mem2Reg`（最大收益！）**：像 `demo.c` 中的 `memcpy(&tmp, p, sizeof(struct Task))`，如果包成函数调用，`&tmp` 会作为实参“逃逸”给子函数，导致 `SROA` 无法把局部结构体 `tmp` 彻底拆散优化；而原地内联成单字段读写后，**`SROA` 当场把整个 `tmp` 栈拷贝完全消灭（0 次栈写 + 0 次栈读）**！
>   2. **避免 CrypDom 额外函数调用开销**：在 CrypDom 下，调用辅助函数不仅多出 `jal/ret`，还可能触发新栈帧的 `setoid sp` 和 `calleesave/calleerestore`，对热路径小拷贝得不偿失；
>   3. **代码体积已由原位循环兜底**：动态长度和 `Count > 4` 不会盲目展开，而是生成一个紧凑循环（且结构体内部若出现 `>= 64` 个连续同构槽位，如 `void *tbl[256]`，还会自动合成嵌套小循环 `cd.run.loop`），实测全 SPEC+App 加权 `.text` 膨胀仅 3%~4%。只有当某个含数十个异构指针字段的巨型结构体在几十处被反复拷贝时，包函数才略省 `.text`，真实 C 程序中极少见。

#### 机制 3：类型化清零与分配初始化（`emitElementZeroInit` / `tryEmitCrypDomMemSet` / `maybeEmitCrypDomCallocInit`）
当 C 代码执行 `memset(p, 0, n)`、`bzero(p, n)` 或 `(T*)calloc(n, sizeof(T))` 时，受保护槽位必须写入经过 QARMAv2-64 加密的 `0/NULL`。我们在此做了 **3 项至关重要的工程与性能优化**：

1. **单遍 `calloc/xcalloc → malloc/xmalloc` 优化（消除双倍写内存）**：
   当程序分配**纯 8 字节指针数组**（如 `void **arr = calloc(1000, 8)`，`ElemSize == 8 && Slots.size() == 1`）时：若先调 `calloc`，libc 会先 `memset(0)` 写满整块内存，紧接着我们又用 `sf.c(0)` 把每个元素重写一遍——内存带宽翻倍！
   `maybeEmitCrypDomCallocInit` 直接在 IR 中把 `calloc(n, 8)` 替换成 `malloc(n * 8)`（把 `xcalloc` 替换成 `xmalloc`），再直接执行一遍加密 `NULL` 写入，**把两遍写内存合并成一遍**！
   ```cpp
   // clang/lib/CodeGen/CGCrypDom.cpp (真实代码节选)
   if (ExactMult8 && (Name == "calloc" || Name == "xcalloc")) {
     // 替换为 malloc(Arg0 * Arg1) / xmalloc(Arg0 * Arg1)
     llvm::CallInst *NewCI = PreB.CreateCall(AllocFn, {TotArg});
     CI->replaceAllUsesWith(NewCI);
     CI->eraseFromParent();
     PtrVal = NewCI;
   }
   ```
2. **尾部柔性数组识别（`hasTrailingFlexibleArray`）**：
   C 语言里极常见“变长结构体”（结构体末尾放 `char data[]`、`data[0]`、`data[1]`，甚至像 GCC `varray_head_tag` 那样放一个包含 `[1]` 数组的 `union`），调用方常写 `calloc(sizeof(Hdr) + extra_bytes, 1)`。如果傻傻地按 `TotalBytes / sizeof(Hdr)` 当数组循环初始化，会把尾部的载荷数据踩烂！
   `hasTrailingFlexibleArray()` 通过 AST 检查最后一个字段是否为柔性数组；若是且 `Arg1 != ElemSize`，则**仅初始化 `ByteOffset + 8 <= FlexHeaderEnd` 的头部受保护槽位**，完美保护尾部变长载荷。
3. **代码体积与 L1I 缓存友好策略**：
   - 常量单对象分配（`CountC <= 1`）：直接直线展开初始化，避免构造循环基本块；
   - 大块连续同构槽位（`RunLen >= 64`，如 GCC 的 `void *table[256]`）：自动合成紧凑小循环 `cd.run.loop`，防止展开 256 条 `sf.c` 撑爆 16 KiB L1I 指令缓存。

#### 机制 4：模块末尾采集全局元数据（`finalizeCrypDomModule`）
在 `CodeGenModule::Release()` 时，扫描本编译单元所有全局变量（如 `demo.c` 中的 `g_head` 和 `g_done_count`）以及 Clang 自动合成的含指针常量（如 `@__const.<fn>.<var>`）：
- `g_done_count` 是普通 `int` → 忽略，零元数据开销；
- `g_head` 是受保护全局指针 → 在名为 `.crypdom_meta` 的自定义段中发射一条 **32 字节** 的编译期输入记录，并写入模块标志 `!{i32 1, !"crypdom-enabled", i32 1}` 通知后续 LLVM Pass 开启 CrypDom 处理。

**`.crypdom_meta` 的编译期数据结构长什么样？和老版本那套复杂结构有何区别？**
在老版本（`SigModeSection.cpp`）中，为了解决“加密该槽位用的对象 ID（`DataID`）”、“该指针初值携带指向的目标 ID（`PointToID`）”以及“跨 `.c` 文件交叉引用”，编译期不得不拆出 **10+ 个独立自定义段**（`.sig_header`、`.sig_got`、`.sig_header_single`、`.sig_header_contig_same`、`.sig_header_sparse_same`、`.sig_id_contig_diff`、`.sig_id_sparse_diff` 以及外置字符串符号名表），链接时再手工做 ID 偏移累加与字符串匹配修补。

新版本把这套结构**彻底统一成了单张定长 32 字节记录表**（`CGCrypDom.cpp` L1071）：

```c
// 每个 .o 目标文件中的 .crypdom_meta 输入记录 (32 Bytes, 小端序)
struct CrypDomMetaInput {
    uint64_t field_addr;  // +0 : R_RISCV_64 重定位 -> 要加密的字段地址 (symbol + byte_offset)
    uint64_t owner_sym;   // +8 : R_RISCV_64 重定位 -> 所属全局对象符号 (等价于老版本的 DataID / 加密用 ID!)
    uint64_t target_sym;  // +16: R_RISCV_64 重定位 -> 初值指向的目标符号 (等价于老版本的 PointToID / 携带 ID!)
    uint8_t  fid;         // +24: 3-bit 字段编号 (0..7)
    uint8_t  form_r;      // +25: 角色位 (0 = sf.d 加密数据, 1 = sf.c 加密指针)
    uint8_t  owner_kind;  // +26: 0 = PC/GOT, 1 = 全局对象(OBJ), 2 = TLS
    uint8_t  target_kind; // +27: 0 = NULL/NONE, 1 = 全局对象(OBJ), 2 = 函数(FUNC/PC), 3 = __raw 对象(RAW)
    uint32_t count;       // +28: 连续同构 8B 槽位个数 (>=1，把大数组游程压缩成 1 条记录!)
};
```

**为什么跨文件交叉引用一下就变简单了？**
因为新版本在编译期**完全不手工分配局部 ID，也不维护字符串符号表**，而是直接把 `owner_sym`（加密用 ID 的归属对象）和 `target_sym`（指针初值指向的跨文件目标对象）写成标准的 ELF **`R_RISCV_64` 符号重定位**！假设 `a.c` 里写了 `struct Task *g_head = &g_default_task;` 而 `g_default_task` 定义在 `b.c`：
- `a.o` 的 `.crypdom_meta` 里，`field_addr = g_head + 0`，`owner_sym = g_head`，`target_sym = g_default_task`（标准未定义外部符号重定位）；
- 链接时，LLD 本来就要做全程序符号解析，它直接把 `target_sym` 绑定到 `b.o` 里唯一的 `lld::elf::Symbol *`，然后通过一张全局哈希表 `DenseMap<Symbol *, uint32_t>` 自动把同一个符号映射成同一个全局 `objId / targetId`！跨编译单元交叉引用、弱符号合并、COMDAT 去重全部由 ELF 原生链接语义一步搞定（第 7 章会继续展示 LLD 如何把它压缩成 24 字节的 `PT_CRYPDOM_META`）。

### 2.3 Demo 演进（第 2 步）：Clang CodeGen 输出的原始 LLVM IR
经过第 2 章，`demo.c` 的 `run_list` 和 `alloc_tasks` 在刚走出 Clang 时变成了这样（注意 `%p.addr` 此时还在栈上！）：

```llvm
; --- run_list (刚离开 Clang CodeGen，尚未做任何优化) ---
define i32 @run_list(ptr %head, i32 %limit) {
entry:
  %head.addr = alloca ptr, align 8
  %tmp       = alloca %struct.Task, align 8
  %p         = alloca ptr, align 8
  ; Clang 对所有局部指针变量都先贴上 !crypdom !{r=1, fid=2}
  store ptr %head, ptr %head.addr, align 8, !crypdom !1    ; !1 = !{i32 1, i32 2}
  %0 = load ptr, ptr %head.addr, align 8, !crypdom !1
  store ptr %0, ptr %p, align 8, !crypdom !1               ; %p 在栈上，马上会被 Mem2Reg 消灭！
  br label %for.cond

for.body:
  %cur = load ptr, ptr %p, align 8, !crypdom !1
  ; >>> 原来的 memcpy(&tmp, p, 32) 被字段级拆解为 1 次普通拷贝 + 3 次加密槽拷贝 <<<
  call void @llvm.memcpy.p0.p0.i64(ptr %tmp, ptr %cur, i64 8, i1 false) ; 偏移 0..7 (id+pad)
  %s_tok = getelementptr inbounds i8, ptr %cur, i64 8
  %d_tok = getelementptr inbounds i8, ptr %tmp, i64 8
  %v_tok = load i64, ptr %s_tok, align 8, !crypdom !0      ; !0 = !{i32 0, i32 0} (r=0, FID=0)
  store i64 %v_tok, ptr %d_tok, align 8, !crypdom !0
  %s_nxt = getelementptr inbounds i8, ptr %cur, i64 16
  %d_nxt = getelementptr inbounds i8, ptr %tmp, i64 16
  %v_nxt = load ptr, ptr %s_nxt, align 8, !crypdom !1      ; !1 = !{i32 1, i32 2} (r=1, FID=2)
  store ptr %v_nxt, ptr %d_nxt, align 8, !crypdom !1
  %s_cb  = getelementptr inbounds i8, ptr %cur, i64 24
  %d_cb  = getelementptr inbounds i8, ptr %tmp, i64 24
  %v_cb  = load ptr, ptr %s_cb, align 8, !crypdom !2       ; !2 = !{i32 1, i32 1} (r=1, FID=1)
  store ptr %v_cb, ptr %d_cb, align 8, !crypdom !2
  ...
  ; 普通全局变量 g_done_count 没有任何 !crypdom 元数据！
  %g = load i32, ptr @g_done_count, align 4
  ...
}

; --- alloc_tasks (calloc 展开为循环加密初始化 3 个受保护槽位) ---
define ptr @alloc_tasks(i64 %n) {
  %raw = call ptr @calloc(i64 %n, i64 32)
  %nonnull = icmp ne ptr %raw, null
  br i1 %nonnull, label %cd.calloc.init, label %cd.calloc.done
cd.calloc.body:
  ; 仅对偏移 +8 (token), +16 (next), +24 (cb) 写加密 0，跳过已由 calloc 清零的 id！
  store i64 0, ptr %slot8,  align 8, !crypdom !0
  store ptr null, ptr %slot16, align 8, !crypdom !1
  store ptr null, ptr %slot24, align 8, !crypdom !2
  ...
}
```

---

## 第 3 章：两阶段 IR Lowering 与中端 `-O2` 优化配合

### 3.1 背景科普：什么是 SSA、`Mem2Reg`、Intrinsic、Alias Analysis 和 `MemorySSA`？
在本科《编译原理》里，这一段是整个中端优化的灵魂：
- **SSA（静态单赋值，Static Single Assignment）**：每个虚拟寄存器只被赋值一次，多分支汇合处用 `φ (phi)` 节点合并。Clang 前端为了简单，把每个 C 局部变量都先用 `alloca` 放到栈上，再用 `load/store` 读写；
- **`Mem2Reg`（`PromotePass`）**：中端第一把神斧！它扫描所有“没有被取地址逃逸的 `alloca`”，把它们从栈上彻底删掉，直接提升成 SSA 虚拟寄存器和 `phi` 节点。
  - **直观 Demo（以 `demo.c` 中的局部指针变量 `struct Task *p = head;` 为例）**：
    ```llvm
    ; === Mem2Reg 之前（刚出 Clang CodeGen）：p 躺在栈上，循环每趟都要做 2 次加密访存！===
    entry:
      %p = alloca ptr, align 8
      store ptr %head, ptr %p, align 8, !crypdom !1            ; 1. 加密写入栈槽
      br label %for.body
    for.body:
      %cur = load ptr, ptr %p, align 8, !crypdom !1            ; 2. 每趟循环解密读一次栈槽 (lf.c)!
      %next_addr = getelementptr i8, ptr %cur, i64 16
      %next = load ptr, ptr %next_addr, align 8, !crypdom !1
      store ptr %next, ptr %p, align 8, !crypdom !1            ; 3. 每趟循环又加密写一次栈槽 (sf.c)!
      br label %for.body

    ; === Mem2Reg（CrypDomPromotePass）之后：%p 栈槽彻底消失，0 次栈加解密！===
    entry:
      br label %for.body
    for.body:
      ; phi 节点含义：若从 entry 进来取值 %head；若从 for.body 下一趟回来取值 %next
      %p.ssa = phi ptr [ %head, %entry ], [ %next, %for.body ] ; 纯虚拟寄存器，根本不碰内存！
      %next_addr = getelementptr i8, ptr %p.ssa, i64 16
      %next = load ptr, ptr %next_addr, align 8, !crypdom !1   ; 只剩真正访问堆节点的 1 次 lf.c！
      br label %for.body
    ```
    **关键设计巧思**：正因为我们把 `CrypDomPromotePass` 安排在 `EarlyLower` **之前**（此时 `%p` 的读写还是标准 `load/store`，只是附带 `!crypdom` 元数据），`Mem2Reg` 才能认识并消除 `%p`！如果先降级成 Intrinsic `@llvm.riscv.crypdom.sf.c(ptr %p, ...)`，`Mem2Reg` 会以为 `%p` 的地址逃逸给了一个函数调用，从而放弃提升，导致所有局部指针变量都惨遭栈加密访存！
- **LLVM Intrinsic（内置函数）**：形如 `@llvm.riscv.crypdom.lf.c(...)` 的特殊函数调用。它不是普通黑盒函数，编译器认识它的精确语义（比如只读内存、不修改其他变量、无副作用），允许中端优化器安全地跨过它移动代码或做公共子表达式消除！
- **Alias Analysis（AA，别名分析）与 `MemoryLocation`**：回答优化器最核心的问题——“指令 A 写的内存和指令 B 读的内存，有没有可能指向同一块地址？”如果能证明不可能重叠，**LICM** 就能把循环里的不变读取提到循环外，**EarlyCSE + MemorySSA** 就能把重复读取直接复用上一次的结果！
- **`InlineCost`（内联代价模型）**：决定要不要把小函数展开到调用点。如果内联器把一条 Intrinsic 错当成昂贵的函数调用，就会拒绝内联小函数，导致性能暴跌。

### 3.2 为什么必须拆成 `EarlyLower` + 标准 `-O2` + `LateLower`？
请看 `llvm/lib/Target/RISCV/RISCVTargetMachine.cpp` 注册的精确 Pass 顺序：

```cpp
// llvm/lib/Target/RISCV/RISCVTargetMachine.cpp (真实代码)
void RISCVTargetMachine::registerPassBuilderCallbacks(PassBuilder &PB) {
  // 阶段 A：-O2 管线最开头
  PB.registerPipelineStartEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level) {
        if (Level != OptimizationLevel::O0)
          MPM.addPass(createModuleToFunctionPassAdaptor(CrypDomPromotePass())); // 1. 先 Mem2Reg!
        MPM.addPass(RISCVCrypDomEarlyLowerPass());                              // 2. 再 EarlyLower!
      });
  // 阶段 B：-O2 管线最末尾
  PB.registerOptimizerLastEPCallback(
      [](ModulePassManager &MPM, OptimizationLevel Level, ThinOrFullLTOPhase) {
        MPM.addPass(RISCVCrypDomLateLowerPass());                               // 3. LateLower!
        if (Level != OptimizationLevel::O0)
          MPM.addPass(createModuleToFunctionPassAdaptor(CrypDomEarlyCSEPass())); // 4. 再跑一次 EarlyCSE!
      });
}
```

**这 4 步的配合堪称环环相扣**：
1. **先跑 `CrypDomPromotePass`（`Mem2Reg`）**：此时指令还是带 `!crypdom` 的普通 `load/store`，`Mem2Reg` 完全认识它们！在我们的 `demo.c` 里，`%head.addr` 和 `%p` 没被取地址，**直接被 `Mem2Reg` 彻底消除**，变成循环头里的 `%p = phi ptr [%head, %entry], [%p.next, %for.body]`——**一次内存都不访问，零加密开销**！
2. **再跑 `RISCVCrypDomEarlyLowerPass`**：把**幸存下来的**带 `!crypdom` 的 `load/store` 替换成精确 Intrinsic（`lf.c/lf.d/sf.c/sf.d`），防止后续 `-O2` 优化器（如 InstCombine、MemcpyOpt）丢掉 `!crypdom` 元数据或把加密访存合并成普通访存！
   同时，在 `IntrinsicsRISCVXCrypDom.td` 中给它们标注最精确的内存属性，并在 `MemoryLocation.cpp` 告知 AA 它们只访问 8 字节内存、在 `InlineCost.cpp` 赋予它们与普通 `load/store` 等价的低内联代价：
   ```tablegen
   // llvm/include/llvm/IR/IntrinsicsRISCVXCrypDom.td
   def int_riscv_crypdom_lf_c
       : DefaultAttrsIntrinsic<[llvm_ptr_ty], [llvm_ptr_ty, llvm_i64_ty],
                   [IntrArgMemOnly, IntrReadMem, NoCapture<ArgIndex<0>>,
                    ReadOnly<ArgIndex<0>>, ImmArg<ArgIndex<1>>],
                   "", [SDNPMemOperand]>;
   ```
   于是整个标准 LLVM `-O2` 管线全速运转！为了方便不熟悉 LLVM 中端的同学，下面用一句话 + `demo.c` 例子科普这 5 个核心 `-O2` 优化 Pass 以及它们为何需要我们精确的 Intrinsic 属性：
   - **SROA（Scalar Replacement of Aggregates，聚合体标量替换）**：把局部结构体/数组 `alloca` 按字段拆散成独立标量变量，再交给 `Mem2Reg` 放进寄存器。在 `demo.c` 里，`tmp` 虽然传给了 `memcpy`，但因为 `memcpy` 已被第 2 章拆成逐字段读写，`SROA` 立刻看出 `tmp.id / tmp.token / tmp.cb` 从未逃逸，直接把整个栈结构体 `tmp` 彻底消灭！
   - **GVN（Global Value Numbering，全局值编号）**：跨基本块给每个表达式/只读内存加载编号，若发现之前已经算过或读过且中间内存没被改写，直接复用旧值、删掉重复计算或重复 `lf.c`。
   - **LICM（Loop-Invariant Code Motion，循环不变量外提）**：把循环体内每趟结果都一样的地址计算或只读加载（例如循环里反复读同一个全局配置指针）提到循环前只执行一次。若不给 `lf.c` 标注 `IntrArgMemOnly + IntrReadMem` 及 `MemoryLocation`（精确 8 字节读），LICM 会保守认为它有副作用而不敢外提！
   - **DSE（Dead Store Elimination，死存储消除）**：若对同一内存地址连续写两次且中间没人读（比如先 `calloc` 写 0、紧接着又覆盖赋值），直接删掉第一次多余的写入。
   - **Inliner（函数内联器）**：把小函数体直接复制展开到调用点，消除调用开销并为上述 4 个 Pass 创造跨函数优化机会。若不在 `InlineCost.cpp` 把 `lf.c/sf.c` 标为与普通 `load/store` 等价的低代价，Inliner 会误以为含加密指令的小函数“太重”而拒绝内联！
3. **优化末尾跑 `RISCVCrypDomLateLowerPass`**：此时函数内联和死代码消除都已完成，只剩真正存活的对象，再精准插桩：
   - **堆分配打标**：对 `malloc/calloc/realloc/strdup` 等调用的返回值插入 `@llvm.riscv.crypdom.setoid(ptr)`；
   - **栈对象逃逸分析与 OID 复用（`doesAllocaEscape`）**：如果一个局部数组只存普通整数（不含指针且不参与 CrypDom 访存），它直接复用当前函数栈帧 OID，**不插入额外的 `setoid`**；只有真正逃逸且含受保护槽位的局部结构体才签发独立 `setoid`；
   - **选择性 `.crypdom_got`（`shouldIndirectGlobal` + `globalNeedsGotInFunction`）**：
     - 扫描 `demo.c` 中的全局变量：`g_done_count` 是普通 `int`，且从未被作为加密指针目标使用 → **保持普通 PC-relative 直接访问，绝不走 `.crypdom_got`！**
     - `g_head` 是全局受保护指针 → 通过 COMDAT 去重的 `.crypdom_got.g_head` 加载带域标签的地址。
   - **补跑 `CrypDomEarlyCSEPass(UseMemorySSA=true)`**：消除 LateLower 新产生的冗余 `.crypdom_got` 地址加载与重复 `lf.c`。
4. **CodeGenPrepare 末尾跑 `RISCVCrypDomSinkGEPPass`**：
   - **`sinkCrypDomConstantGEPs`**：把跨基本块复用的 `getelementptr %p, 16` 下沉到 `lf.c` 所在基本块内（因为下一章的 SelectionDAG 是按单个基本块建图的，跨块 GEP 看不到常量偏移，无法折叠进指令！）；
   - **`sinkCrypDomEntrySetOids`**：把函数入口处仅在冷分支里用到的局部 `alloca` 的 `setoid` 下沉到冷分支里，避免热路径白白执行 `setoid`。

### 3.3 Demo 演进（第 3-4 步）：走出中端优化后的精炼 LLVM IR
看 `demo.c` 经过 `Mem2Reg + EarlyLower + -O2(SROA/LICM) + LateLower + SinkGEP` 后有多清爽：

```llvm
define i32 @run_list(ptr %head, i32 %limit) {
entry:
  %cmp0 = icmp sgt i32 %limit, 0
  %nonnull0 = icmp ne ptr %head, null
  %enter = and i1 %cmp0, %nonnull0
  br i1 %enter, label %for.body, label %for.end

for.body:
  ; %p 已被 Mem2Reg 提升成纯 SSA 寄存器，零栈访存！
  ; %tmp 已被 SROA 彻底消灭，直接从 %p 解密读字段！
  %i   = phi i32 [ 0, %entry ], [ %i.next, %for.latch ]
  %p   = phi ptr [ %head, %entry ], [ %p.next, %for.latch ]
  %sum = phi i32 [ 0, %entry ], [ %sum2, %for.latch ]

  %id    = load i32, ptr %p, align 8                                       ; 普通 lw！
  %gep8  = getelementptr inbounds i8, ptr %p, i64 8                        ; 已下沉至同块！
  %tok   = call i64 @llvm.riscv.crypdom.lf.d(ptr %gep8, i64 0)             ; r=0, FID=0
  %gep24 = getelementptr inbounds i8, ptr %p, i64 24
  %cb    = call ptr @llvm.riscv.crypdom.lf.c(ptr %gep24, i64 1)            ; r=1, FID=1
  %sum1  = add i32 %sum, ...
  %hascb = icmp ne ptr %cb, null
  br i1 %hascb, label %call.cb, label %for.latch

call.cb:
  %r     = call i32 %cb(ptr %p)                                            ; 间接调用
  br label %for.latch

for.latch:
  %sum2   = phi i32 [ %sum1, %for.body ], [ %sum_cb, %call.cb ]
  %gep16  = getelementptr inbounds i8, ptr %p, i64 16
  %p.next = call ptr @llvm.riscv.crypdom.lf.c(ptr %gep16, i64 2)           ; r=1, FID=2
  ...

for.end:
  ; 普通全局变量 g_done_count 直接 PC-relative 读写，完全不走 GOT！
  %g = load i32, ptr @g_done_count, align 4
  %g2 = add i32 %g, %sum.lcssa
  store i32 %g2, ptr @g_done_count, align 4
  ; 调用外部 libc printf -> 后端将自动生成 SWITCHS！
  %call = call i32 (ptr, ...) @printf(ptr @.str, i32 %sum.lcssa)
  ret i32 %sum.lcssa
}

define ptr @alloc_tasks(i64 %n) {
  %raw = call ptr @calloc(i64 %n, i64 32)
  %obj = call ptr @llvm.riscv.crypdom.setoid(ptr %raw)                     ; LateLower 插入 setoid！
  ; 后续循环使用带 fresh OID 的 %obj 写入加密 NULL/0！
  ...
}
```

---

## 第 4 章：指令选择（SelectionDAG）与地址偏移折叠

### 4.1 背景科普：什么是 TableGen (`.td`)、SelectionDAG 和 MachineIR (`MIR`)？
走出中端优化后，LLVM 就要把平台无关的 IR 翻译成 RISC-V 专属的机器指令了，这叫**后端（CodeGen）**：
- **TableGen（`.td` 文件）**：LLVM 用一种领域专用语言（DSL）描述每条 RISC-V 指令的二进制编码位域、输入输出操作数、副作用与延迟，编译 LLVM 时自动生成 C++ 表格。
- **SelectionDAG（`SelDAG`，选择有向无环图）**：LLVM 后端按**单个基本块**把 LLVM IR 转换成一张数据依赖 DAG 图（节点是操作如 `add`/`load`/`lf.c`，边是数据流）。**指令选择（`ISelDAGToDAG`）**就像“拼图游戏”：用一条 RISC-V 硬件指令去覆盖 DAG 里的多个节点（比如把 `add(base, 16)` + `lf.c(..., fid=2)` 两块拼成一条 `lf.c rd, 16(base), 2`）！
- **MachineIR（`MIR`）**：指令选择完成后，DAG 再次线性化为类似汇编的 **MachineIR**。此时的指令已经是真正的 RISC-V 指令名（如 `CD_LF_C`、`ADDI`），但操作数还是**无限多个虚拟寄存器 `%0, %1, ...`**（SSA 形式），且还没分配物理寄存器（`a0..a7, s0..s11`）和栈帧。

### 4.2 巧妙的 32-bit 机器码位域压缩（`RISCVInstrInfoXCrypDom.td`）
RISC-V 标准加载指令（I-type）的立即数只有 12 bit。`lf.c` 既要装字节偏移量 `imm`，又要装 3-bit `FID`，怎么塞进 32 位定长指令里？
**巧思**：所有受保护的指针和 `__rand` 槽位都是 **8 字节对齐**的，字节偏移量的最低 3 位恒为 `000`！于是我们把 12 位立即数拆成“高 9 位 = 8 字节步长的有符号偏移（覆盖 `[-2048, +2040]` 字节）+ 低 3 位 = `FID`”：

```
I-type 加密加载 (lf.c / lf.d, opcode = 0x0B):
 31       23 22   20 19   15 14   12 11    7 6      0
+-----------+-------+-------+-------+-------+--------+
| imm[11:3] |  fid  |  rs1  |funct3 |  rd   |  0x0B  |
+-----------+-------+-------+-------+-------+--------+
  9-bit 8B步长  3-bit   基址   0=lf.d  目标    CUSTOM_0
  (-2048..2040) FID     寄存器 1=lf.c  寄存器

S-type 加密存储 (sf.c / sf.d, opcode = 0x0B):
 31       25 24   20 19   15 14   12 11 10 9   7 6      0
+-----------+-------+-------+-------+-----+-----+--------+
| imm[11:5] |  rs2  |  rs1  |funct3 |4..3 | fid |  0x0B  |
+-----------+-------+-------+-------+-----+-----+--------+
```

在 `RISCVInstrInfoXCrypDom.td` 中，只需定义一个 `simm12_lsb000` 操作数谓词（`isShiftedInt<9, 3>(Imm)`），汇编器、反汇编器与指令选择器便全部自动生效！

### 4.3 `ISelDAGToDAG` + `RISCVFoldMemOffset`：双层消除额外 `addi`
1. **DAG 阶段（`RISCVISelDAGToDAG.cpp`）**：匹配 `(int_riscv_crypdom_lf_c (add Base, Off), FID)`，只要 `Off` 满足 `isShiftedInt<9, 3>`，直接生成带立即数偏移的 `CD_LF_C`（并携带精确的 `MachineMemOperand` 供后续别名分析）；
2. **MIR 阶段（`RISCVFoldMemOffset.cpp`）**：有些 `ADDI tmp, base, off` 因为跨指令/优化顺序躲过了 DAG 折叠。我们在 `RISCVFoldMemOffset` 中扩展支持 `CD_LF_C/D`、`CD_SF_C/D`，把残留的 `ADDI tmp, base, 16` + `CD_LF_C rd, 0(tmp), 2` 合并成单条 `CD_LF_C rd, 16(base), 2`！
3. **跨域调用、外部回调与 `__raw` 原生编译模式（全栈协作）**：
   - **① 怎么检测外部未保护库函数？** 分布在前端、中端、后端三道防线：
     1. **前端 AST 检测（`CrypDomUtils.h::isExternalRawFunction` + `CodeGenModule.cpp`）**：凡满足下列之一的函数声明，都会在 IR 函数上自动贴上 **`"crypdom-raw"`** 属性（调用点贴 `"crypdom-raw-call"`）：
        - 源码显式标注了 `__raw` 属性；
        - 只有声明没有定义体（`!FD->isDefined()`）、声明位于**系统头文件**（`SourceManager::isInSystemHeader(Loc)`，如 `<stdio.h>` 里的 `printf`），且**不在 `libcrypdom` 白名单内**（`isLibCrypDomFunction` 包含 `qsort/bsearch/getopt/pthread_create/atexit` 等——这些函数已在 `libcrypdom` 中用 `-mcrypdom` 重新编译，属于受保护域内代码，不走 raw！）。
     2. **中端兜底（`RISCVCrypDomEarlyLower.cpp`）**：把中端优化器新合成的库函数声明（例如 `LoopIdiomRecognize` 合成的 `memcpy`/`memset`）自动补标为 `"crypdom-raw"`。
     3. **后端降级（`RISCVISelLowering.cpp`）**：检测到调用目标带 `"crypdom-raw-call"`、被调函数带 `"crypdom-raw"`、或为编译器内置外部符号（`ExternalSymbolSDNode`，如软浮点库函数）时，自动将 `CALL` 降级为 `PseudoCD_SWITCHS_DIR`（走标准 PLT + `SWITCHS` 指令，进入前冻结 ShadowReg / 关闭 `CDCSR.EN`，返回时自动恢复）。
   - **② 外部库函数回调（Callback）问题怎么解决？** 如果未保护的 `libc`（此时硬件处于 `CDCSR.EN=0` 裸态）直接回调用户写好的加密函数（如 `qsort` 的 `cmp` 或信号处理函数），加密函数一执行 `lf.c` 就会因域状态/栈 OID 不匹配而失败。我们按场景分三层彻底解决：
     1. **高阶回调库函数（`qsort`、`bsearch`、`pthread_create`、`atexit` 等）→ `libcrypdom` 同域实现**：将这些需要调用户回调的标准库函数用 `-mcrypdom` 编译进 `libcrypdom`。调用方、库函数、用户回调全程在 CrypDom 域内执行，传给回调的参数自带合法 ShadowReg，根本不发生跨域！
     2. **写回用户指针槽的 libc 函数（`vfprintf/vsprintf/vsnprintf`、`strtol/strtod` 的 `*endptr`、`environ`）→ `EarlyLower` 自动重定向**：中端将它们自动重定向至 `libcrypdom` 的 `__crypdom_v*printf` / `__crypdom_strto*` / `__crypdom_environ` 包装器，确保写回用户的指针经由 `sf.c` 加密而非裸 libc 明文写坏。
     3. **操作系统/CRT 裸态回调入口（`signal`/`sigaction`、`@llvm.global_ctors`/`global_dtors`）→ `"crypdom-raw-entry"` + 内核配合**：`EarlyLower` 给所有全局构造/析构函数自动打上 `"crypdom-raw-entry"` 属性，强制其函数序言无条件执行 `setoid sp, sp` 建立合法栈帧 OID（因为裸态 CRT 传进来的 `sp` 的 `V=0`）；信号回调则由 FreeBSD 内核信号分发路径在切入用户 handler 时同步恢复 `CDCSR.EN` 状态。
   - **③ 如何让特定函数“保持老的/普通非加密”编译方式？**
     只需在 C 函数声明或定义上添加 **`__raw`**（即 `__attribute__((crypdom_raw))`）！`CodeGenModule.cpp` 会自动给它贴上 **`"crypdom-raw"` + `NoInline`**（禁止内联以防止裸代码与加密代码混在同一函数内破坏域边界）：
     - Clang CodeGen 中 `isFunctionCrypDomSkipped()` 直接跳过该函数的所有 `!crypdom` 标注与 `memcpy` 拆解；
     - LLVM 中端 `EarlyLower`/`LateLower` 跳过该函数内所有插桩；
     - 后端 `RISCVFrameLowering` 为它生成完全标准的 RISC-V 普通序言/尾声；
     - Post-PEI `RISCVCrypDomMIRVerifier` 甚至强制断言该函数内**0 条 CrypDom 指令**！当加密函数调用它时，自动通过 `SWITCHS` 安全跨越域边界。

### 4.4 Demo 演进（第 5 步）：指令选择 + 偏移折叠后的 SSA MachineIR
看 `demo.c` 循环体经过 SelectionDAG 和 `FoldMemOffset` 后，3 条 `getelementptr` 全部消失，直接折叠成 3 条带立即数偏移的加密指令：

```text
bb.for.body:
  %p:gpr   = PHI %head, %bb.entry, %p_next, %bb.for.latch
  %sum:gpr = PHI %zero, %bb.entry, %sum2,   %bb.for.latch
  %id:gpr  = LW %p, 0                     ; 普通读 id (+0)
  %tok:gpr = CD_LF_D %p, 8, 0             ; 偏移 +8 直接折叠！无需 addi！
  %cb:gpr  = CD_LF_C %p, 24, 1            ; 偏移 +24 直接折叠！
  ...
  ; 间接调用 cb(p):
  $x10 = COPY %p
  PseudoCALLIndirect %cb, implicit-def $x10
  %ret_cb:gpr = COPY $x10
  ...
bb.for.latch:
  %p_next:gpr = CD_LF_C %p, 16, 2         ; 偏移 +16 直接折叠！
```

---

## 第 5 章：Pre-RA 三态格数据流分析与栈帧生成

### 5.1 背景科普：什么是寄存器分配（RA）、Spill/Reload、数据流格与栈帧？
- **寄存器分配（Register Allocation, RA）**：把 MachineIR 中无限多个虚拟寄存器（`%p, %tok, %cb, %sum...`）映射到有限的物理寄存器（`a0..a7, t0..t6, s0..s11`）。
- **溢出（Spill）与重载（Reload）**：当活跃变量超过物理寄存器总数（或者跨函数调用需保存现场）时，RA 会把部分虚拟寄存器临时存到当前函数的栈槽里（Spill），用时再读回来（Reload）。
- **核心难题**：到了后端，所有寄存器都是 64 位 `GPR`。如果一个被溢出的寄存器装的是**普通整数 `%sum`**，用普通 `sd/ld` 溢出就够了；但如果装的是**受保护指针 `%p` 或 `%cb`**，必须用 `sf.c/lf.c` 加密溢出（否则栈上泄露明文，且重载时 `ShadowReg` 会丢掉变 0，下次解引用直接崩溃！）。
- **数据流分析与单调格（Monotone Lattice）**：本科《编译原理》第九章（龙书经典内容！）教过我们——给每个程序变量赋予一个偏序集合（格）中的状态，不断沿控制流/数据流应用单调传递函数并取上确界（`join`），有限步内必定收敛到唯一不动点！

### 5.2 核心算法：`RISCVCrypDomVRegClassifier`（876 行）

在寄存器分配**之前**（`addPreRegAlloc`，此时 MIR 仍是 SSA 形式！），我们运行 `RISCVCrypDomVRegClassifier`，求解每个虚拟寄存器的 **4 元 / 3 态单调格**：

```mermaid
graph TB
    T["DomPtr (最高格点)\n受保护指针，携带有效 ShadowReg\n溢出必须走 sf.c / lf.c (FID=3)"]
    M["RandData (中间格点)\n__rand 加密数据\n溢出必须走 sf.d / lf.d (FID=0)"]
    B["PlainData (普通格点)\n普通整数/浮点\n溢出走普通 sd / ld (零加密开销!)"]
    U["Unknown (底元素 ⊥)"]
    T --- M --- B --- U
```

算法分为精妙的**前向不动点传播 + 反向传递需求推断**两步：

1. **步骤一：前向不动点传播（Forward Fixed-Point Propagation）**：
   - **初始化种子**：
     - `CD_LF_C`、`CD_SETOID`、帧索引地址 `ADDI rd, %stack.i, 0`、函数指针参数 `a0..a7` → `DomPtr`；
     - `CD_LF_D` → `RandData`；
     - 其他常量/普通算术 → `PlainData`。
   - **传递函数（`evalInstruction`）**：精确镜像硬件 `ShadowReg` 传播规则！
     - `ADDI/ANDI` 继承源操作数分类（`DomPtr + 常量 = DomPtr`）；
     - `ADD/SUB` 若一端 `DomPtr` 且另一端 `PlainData`，结果仍为 `DomPtr`；两端都是 `DomPtr`（指针相减求差）→ `PlainData`；
     - `PHI` 节点对所有前驱取上确界 `joinRegClass(Acc, Lookup(Op))`（保证安全保守：只要有一条路径可能是指针，合并后就按指针保护！）。
   - **不动点循环**：最多迭代 32 轮直至 `Changed == false` 收敛。
2. **步骤二：反向传递指针需求推断（Transitive Backward Pointer-Demand Inference）**：
   - **为什么要反向推断？** 考虑 C 代码里的间接调用 `void *p = fn_ptr();`（比如 `libxml2` 的自定义 `xmlMalloc()`）。在 MachineIR 层，`PseudoCALLIndirect %fn_ptr` 返回的 `$x10` 看不到被调函数的类型签名，前向传播只能先猜它是 `PlainData`！如果 `%p` 随后被溢出到栈上，就会错用普通 `sd/ld` 丢掉它的 `ShadowReg`！
   - **算法**：建立反向工作队列 `DemandDomPtr`：凡是被用作 `CD_LF_C/D`、`CD_SF_C/D` 的基址、作为 `CD_SF_C` 的存储值、作为指针参数传给子函数、或作为指针返回值的寄存器，全部打上需求标记，并沿 `COPY / PHI / ADDI / Select` 反向回溯传播到间接调用的返回值定义处，将其精准提升为 `DomPtr`！
3. **防止合并器破坏分类**：在 `PHIElimination.cpp` 和 `RegisterCoalescer.cpp` 中禁止把 `DomPtr` 与 `PlainData` 强行合并到同一寄存器生命期。随后在 RA 阶段（`RISCVInstrInfo::storeRegToStackSlot` / `loadRegFromStackSlot`），直接查该分类表实现 **`-mcrypdom-spill=ptr-only`**——只加密指针和 `__rand` 数据的溢出！

> [!NOTE]
> **深度对比：为什么老版本没推断完、很尴尬，而新版本彻底解决了？算法的“可证明”与“启发式”边界在哪？**
> 1. **老版本（`RISCVSpillDataPropagation.cpp`，仅 207 行）为什么极其尴尬？**
>    老版本走的是**相反的“窄白名单 + 仅沿 `COPY` 单跳传播”**路线：
>    - 它默认把所有未识别的寄存器都当成指针（宁杀错不放过），只把一小撮硬编码算术指令（`LW/MUL/DIV/AND/OR/XOR/SLL...`）标记为纯数据种子；因为怕误杀指针，连 `LD` 和 `ADDW/ADDIW` 都被迫从种子表里删掉了（老仓库甚至留着 `delete ld for data prograte`、`delete addw and addwi, avoid may be better than fix` 的提交记录！）；
>    - 它的传播循环里**只认 `TargetOpcode::COPY` 这一种指令**！不处理 `PHI` 合并、不处理 `ADD/ADDI/SUB`、也没有不动点迭代——只要一个普通整数在循环里过了一次 `PHI` 或加法，老版本就立刻丢失“数据”标签，只能被迫加密溢出！
> 2. **新版本（`RISCVCrypDomVRegClassifier.cpp`，876 行）为何能一步到位？**
>    我们把思路彻底翻转：以**硬件产生有效 ShadowReg 的唯一来源**（`CD_LF_C`、`CD_SETOID`、`FrameIndex`、指针入参）作为 `DomPtr` 种子，并把整张格的传递函数做成**硬件 ShadowReg 传播规则的精确镜像**（支持 `PHI` 取上确界、`ADDI` 保持分类、`ADD(DomPtr, Plain) = DomPtr`、`SUB(DomPtr, DomPtr) = Plain` 等），再用反向指针需求推断补齐间接调用盲区。普通整数不管穿过多少层循环和算术，都不会被误标成 `DomPtr`！
> 3. **理论界定：哪些可严格证明，哪些是保守近似/启发式？**
>    - **可严格数学证明的部分（终止性与过程内完备性）**：该格高度有限（`Unknown < PlainData < RandData < DomPtr`，高度 `h = 3`），所有指令传递函数与 `PHI` 的 `join` 操作均严格**单调（Monotone）**。由数据流分析经典的 **Knaster–Tarski / Kleene 不动点定理**，前向迭代必在有限步内终止并收敛到唯一最小不动点；对于一切**过程内显式数据流**（不经间接调用/内联汇编/整型强转隐藏的指针），分类结果在数学上是完备且声音（Sound）的。
>    - **工程保守近似 / 启发式补全的部分**：在**过程间与弱类型边界**（例如间接函数指针调用返回 `$x10`、`uintptr_t` 与 `void*` 互转、内联汇编），静态单函数 MIR 视角在理论上不可判定。对此我们采用两道安全兜底：① **反向指针需求推断**（只要下游任何地方把它当 `lf/sf` 基址或 `sf.c` 存值，就反向提格为 `DomPtr`）；② **上确界保守策略**（`DomPtr` 在格顶端，多路径汇合时宁可多加密一次绝不漏加密），再配合第 6 章的 `RISCVCrypDomMIRVerifier` 做编译期一致性断言。

### 5.3 三档函数序言/尾声生成（`RISCVFrameLowering.cpp`）
在本科课本里，函数调用约定规定被调用者（Callee）若修改了 `ra`（返回地址）或 `s0..s11`（被调用者保存寄存器），必须在函数开头（Prologue）存入栈帧，返回前（Epilogue）恢复。在 CrypDom 下，函数还可能需要为自己的栈帧签发独立 `OID`（`setoid sp, sp`）。

我们在 `RISCVFrameLowering.cpp` 实现了**三档渐进式优化**，按需付出最小代价：

| 档位 | 触发条件 | 序言/尾声实际生成指令 | 性能/体积收益 |
| :--- | :--- | :--- | :--- |
| **第 1 档：叶函数跳过** | 不调用子函数、无受保护局部栈对象 | **0 条 CrypDom 指令**（直接用普通 `sp`） | 彻底消除小函数调用开销 |
| **第 2 档：`ra-only` 快路径** | 只保存 `ra`（`Seq == 0x10`，不用 `s0..s11`） | 单条 `sf.c ra, off(sp), 4` + 单条 `lf.c ra, off(sp), 4` | 省去 8B V-bitmap 槽位与宏指令微码开销 |
| **第 3 档：多寄存器宏指令** | 需保存 `ra` + 多个 `s0..sK`（如 `demo.c` 中的 `run_list`） | 单条 `calleesave Seq, off(sp)` + 单条 `calleerestore Seq, off(sp)` | 把 10+ 条加密保存指令压成 1 条，大幅缩小 `.text` |

```cpp
// llvm/lib/Target/RISCV/RISCVFrameLowering.cpp (真实代码节选)
if (Seq == 0x10) {
  // 第 2 档：ra-only 快路径，单条 sf.c ra，无需 V-bitmap 槽！
  emitCrypDomStoreCS(RISCV::X1, CSOff, /*IsKill=*/false);
} else if (Seq != 0) {
  // 第 3 档：单条 CD_CALLEESAVE 宏指令自动打包 V-bitmap 并按位加密保存 ra + s0..sK
  auto MIB = BuildMI(MBB, MBBI, DL, TII->get(RISCV::CD_CALLEESAVE))
                 .addImm(Seq).addReg(SPReg).addImm(CSOff)
                 .setMIFlag(MachineInstr::FrameSetup);
  addCrypDomCSImplicitRegs(MIB, RegState::Implicit);
}
```

### 5.4 Demo 演进（第 6 步）：`run_list` 的虚拟寄存器分类表与栈帧选择
在 `demo.c` 的 `run_list` 中：
- **`RISCVCrypDomVRegClassifier` 判定结果**：
  - `%p`、`%p_next`、`%cb` → **`DomPtr`**（跨 `cb(p)` 间接调用保存在 `s0/s1`，由 `calleesave` 硬件自动检测其 `V=1` 并加密存储！若发生局部溢出则走 `sf.c/lf.c`）；
  - `%tok` → **`RandData`**（若溢出则走 `sf.d/lf.d`）；
  - `%i`、`%limit`、`%id`、`%sum`、`%ret_cb` → **`PlainData`**（跨调用保存在 `s2/s3` 时其 `V=0`，`calleesave` 硬件自动跳过加密！局部溢出走普通 `sd/ld`！）。
- **`RISCVFrameLowering` 档位选择**：
  - `run_list` 跨间接调用需要保存 `ra, s0..s4` → 自动选用 **第 3 档 `calleesave 0x15, off(sp)`**；
  - `alloc_tasks` 只需要保存 `ra`（若仅需 1 个 callee-saved 寄存器以外的调用）→ 若只需 `ra` 则选用 **第 2 档 `ra-only` 单条 `sf.c ra`**。

---

## 第 6 章：Post-RA 局部延迟隐藏调度与 MIR 校验

### 6.1 背景科普：什么是 Post-RA 指令调度与 RAW/WAR/WAW 冒险？
在本科《计算机体系结构》和《编译原理》里我们学过：**加载-使用延迟（Load-Use Latency）**。
普通 `ld` 命中 L1D 大约需要 3~4 周期；而 CrypDom 的 `lf.c / lf.d` 除了 L1D 读取，还要多经过 `1~3` 周期的 QARMAv2-64 硬件解密！如果刚执行完 `lf.c a1, 16(s0), 2`，**下一条指令立刻就用 `a1`**（例如 `beqz a1, .Ldone` 或 `lw a2, 0(a1)`），流水线就会出现气泡。

**指令调度**就是“在不改变程序正确结果的前提下，调整指令先后顺序，把无关的指令插到加载指令和使用指令之间，把解密延迟掩盖掉！”
- **Pre-RA 调度**：寄存器分配前调度，缺点是把变量生命期拉长容易导致更多寄存器溢出；
- **Post-RA 调度**：寄存器分配**之后**（所有操作数都已是物理寄存器 `a0, s0, t0...`）再局部微调顺序，绝不会引入新溢出！
- **三条物理寄存器冒险红线（绝对不能跨越）**：
  - **RAW（读后写/真依赖）**：A 写 `a0`，B 读 `a0` → B 不能移到 A 前面；
  - **WAR（写后读/反依赖）**：A 读 `a0`，B 写 `a0` → B 不能移到 A 前面；
  - **WAW（写后写/输出依赖）**：A 写 `a0`，B 也写 `a0` → 顺序不能颠倒。

### 6.2 核心算法：`RISCVCrypDomPostRASched`（394 行，两阶段局部调度）
为什么我们不直接去改 LLVM 全局通用机器调度表，而是专门写一个 `RISCVCrypDomPostRASched` Pass？
因为修改全局调度表容易破坏紧凑循环原有的指令排布甚至干扰 `raw` 基准测试。我们的专属 Pass **只扫描包含 `CD_LF_C / CD_LF_D` 的基本块**，对不含加密加载的代码和 `raw` 编译 **100% 零触碰**！

对基本块内每一条 `CD_LF_C / CD_LF_D` 指令 `L`，先用 `findFirstConsumer()` 找出它的首个消费者 `U` 及两者间隔的真实指令数 `Gap`。若 `Gap < TargetGap`（默认 `TargetGap = 4` 条指令），依次执行两个阶段：

```mermaid
flowchart TB
    subgraph Before["调度前 (L 与消费者 U 紧贴，Gap = 0，3 周期解密延迟完全暴露!)"]
        direction TB
        B1["I1: lw   a1, 0(s0)       (普通加载，与 L 无冒险)"]
        B2["I2: sw   a3, 0(s3)       (同基址不同偏移或不同栈槽，无冲突 Store)"]
        B3["L : lf.d a2, 8(s0), 0    ◀── 解密加载 a2 (3c 延迟)"]
        B4["U : andi a2, a2, 255     ◀── 紧贴 L 立刻使用 a2! (非分支消费者)"]
        B5["I3: addi s1, s1, 1       (同基本块内 U 之后的无关纯 ALU)"]
        B6["T : beqz a3, .Llatch     (分支硬屏障，绝不跨越!)"]
        B1 --> B2 --> B3 --> B4 --> B5 --> B6
    end

    subgraph After["Post-RA 调度后 (L 与 U 之间塞入 3 条无关指令，Gap = 3，延迟被隐藏!)"]
        direction TB
        A1["L : lf.d a2, 8(s0), 0    ◀── Phase A: 向上提拉越过 I1、I2!"]
        A2["I1: lw   a1, 0(s0)"]
        A3["I2: sw   a3, 0(s3)"]
        A4["I3: addi s1, s1, 1       ◀── Phase B: 从非分支 U 后借调同块纯 ALU!"]
        A5["U : andi a2, a2, 255     ◀── 此时距离 L 已隔开 3 条指令!"]
        A6["T : beqz a3, .Llatch     (控制流分支位置纹丝不动!)"]
        A1 --> A2 --> A3 --> A4 --> A5 --> A6
    end

    Before ==>|"Phase A 上提 L + Phase B 同块借调纯 ALU"| After
```

- **Phase A（向上提拉 `L`）**：扫描 `L` 之前的指令 `Prev`，只要满足以下 4 个条件就把 `L` 挪到 `Prev` 前面：
  1. `Prev` 不是硬屏障（`isHardBarrier`：函数调用、分支/跳转、返回、`calleesave`/`setoid`/`switchs`、内存栅栏等），也不是另一条 `CD_LF_*`；
  2. `hasRegHazard(*L, Prev, TRI) == false`（无任何物理寄存器 RAW/WAR/WAW 冒险）；
  3. `hasLoadStoreHazard(*L, Prev, MFI) == false`：若 `Prev` 是 Store，通过 `getMemBaseOffsetSize()` 解析双方的 `(BaseReg, ImmOff, AccessSize)`，**只有当能严格证明“同基址且字节区间不重叠”或“分属不同栈溢出槽”时才允许跨越**，否则保守停止；
  4. 移动后清除涉及指令上的 `kill` 标志，保证物理寄存器活跃性元数据合法。
- **Phase B（向后借调同块纯 ALU 填槽）**：若 Phase A 结束后 `Gap` 仍小于 `TargetGap`（比如 `L` 紧挨着算基址的 `addi`，没法往上提）：
  - **严格前提（绝不改变控制流！）**：源码开头第一行即检查 `if (isHardBarrier(*UIt)) continue;`——**如果消费者 `U` 本身是分支指令（如 `beqz`）或函数调用，Phase B 直接放弃，绝对不会把分支后面的指令挪到分支前面！**
  - 只有当 `U` 是普通非屏障消费者（如上图中的 `andi a2, a2, 255` 或 `lw`）时，才在**同一个基本块内**向 `U` 之后最多窥视 8 条指令（`Window = 8`，遇分支/硬屏障立即停止），寻找满足 `!Cand.mayLoadOrStore()`（**严格非访存纯 ALU，确保即使 `U` 触发内存异常也绝不破坏精确异常语义！**）且与 `[U .. Cand)` 之间所有指令均无寄存器冒险的指令 `Cand`，将其插入到 `U` 之前，把 `L` 与 `U` 之间的距离进一步拉大！

#### 编译器内部“质检员”：`RISCVCrypDomMIRVerifier`（`RISCVCrypDomVRegClassifier.cpp` L754–860）
在 PEI（序言/尾声插入）之后、真正输出汇编之前，我们额外挂了一个 **`RISCVCrypDomMIRVerifier`** 校验 Pass。它不是给最终用户处理运行时错误的，而是**给编译器自身做内部正确性自检的“保险丝”**（类似 LLVM 自带的 `-verify-machineinstrs`），遍历每个函数的每一条机器指令，强制校验 **4 条铁律**：
1. **`__raw` 域隔离铁律**：带 `"crypdom-raw"` 属性的函数内，绝对禁止出现任何 CrypDom 指令（`lf/sf/setoid/calleesave/switchs` 等）；
2. **偏移编码合法性**：所有 `CD_LF_C/D`、`CD_SF_C/D` 的立即数偏移必须满足 `isValidCrypDomMemOffset(Off)`（8 字节对齐且未越界）；
3. **FID 范围合法性**：所有 `lf/sf` 的 `FID` 必须严格落在 `0..7` 之间；
4. **栈溢出槽加密一致性铁律（最核心！）**：统计函数内每个 RA 栈溢出槽 `FI` 的写入类型掩码 `StoreMask`（`bit0=sf.c`, `bit1=sf.d`, `bit2=sd`）和读取类型掩码 `LoadMask`（`bit0=lf.c`, `bit1=lf.d`, `bit2=ld`），强制要求 **`LoadMask ⊆ StoreMask`**（即绝不允许往某栈槽只用明文 `sd` 写过、却用密文 `lf.c` 读出，或反之！同时通过子集关系兼容 `StackSlotColoring` 在不相交生命期复用同一栈槽）。

**如果出现违例了怎么解决？**
`MIRVerifier` 会立刻调用 `report_fatal_error(...)` **终止编译**，并打印精确的报错信息（如 `mismatched spill reload/store kinds on FI#3 in foo`）。这意味着编译器自身的某个上游 Pass 出了 Bug——编译器维护者只需对报错函数加 `-mllvm -print-after-all` 检查 MIR 演化，定位是 `VRegClassifier` 漏分类、`RegisterCoalescer` 错合并、还是 `RegScavenger` 紧急溢出误用了明文 `sd/ld`，修复对应 Pass 后重新编译即可。把隐蔽的运行时 QARMA 解密崩溃提前拦截在编译期，极大降低了排障成本！

### 6.3 Demo 演进（第 7 步）：`run_list` 循环体调度前后汇编对比
看 `demo.c` 的 `run_list` 循环体最终生成的 RISC-V 汇编（对比 Post-RA 调度前后）：

```asm
# ============ 调度前 (lf.c 与 beqz/使用指令紧贴) ============
.Lfor.body:
  lw    a1, 0(s0)          # 读普通 int id
  lf.d  a2, 8(s0), 0       # 读加密 token (r=0, FID=0)
  andi  a2, a2, 255        # <--- 紧跟 lf.d，直接撞上 3 周期解密延迟！
  addw  a1, a1, a2
  addw  s2, s2, a1
  lf.c  a3, 24(s0), 1      # 读加密函数指针 cb (r=1, FID=1)
  beqz  a3, .Llatch        # <--- 紧跟 lf.c，分支预测或解析等待解密结果！
  mv    a0, s0
  jalr  a3
  addw  s2, s2, a0
.Llatch:
  addi  s1, s1, 1          # i++
  lf.c  s0, 16(s0), 2      # p = p->next (r=1, FID=2)
  beqz  s0, .Lend          # <--- 紧跟 lf.c，等待 p->next 解密！
  blt   s1, s3, .Lfor.body

# ============ 经 RISCVCrypDomPostRASched 调度后 ============
.Lfor.body:
  lf.d  a2, 8(s0), 0       # Phase A: 提前到最前面，与 lw 并行执行！
  lf.c  a3, 24(s0), 1      # 提前发出函数指针加载，与前面指令重叠解密！
  lw    a1, 0(s0)          # 在等待 a2/a3 解密期间白嫖完成普通 lw！
  andi  a2, a2, 255        # a2 此时已解密就绪
  addw  a1, a1, a2
  addw  s2, s2, a1         # 在等待 a3 解密期间白嫖完成加法！
  beqz  a3, .Llatch        # a3 此时也已解密就绪！
  mv    a0, s0
  jalr  a3
  addw  s2, s2, a0
.Llatch:
  lf.c  s0, 16(s0), 2      # Phase A: 提到 i++ 之前！
  addi  s1, s1, 1          # 利用解密延迟槽完成 i++！
  beqz  s0, .Lend
  blt   s1, s3, .Lfor.body
```

---

## 第 7 章：链接器 LLD 与运行时加载

### 7.1 背景科普：ELF 段（Section）、程序头（Program Header）与 `rtld-elf`
编译完多个 `.c` 文件得到 `a.o, b.o, demo.o` 后，**链接器（LLD）**做两件事：
1. **符号解析与重定位（Relocation）**：确定 `g_head`、`run_list` 等符号在最终虚拟地址空间中的具体地址；
2. **合并输入节（Input Section）到输出段（Segment / Program Header `PT_*`）**：操作系统加载 ELF 时只看 Program Header 表（`PT_LOAD` 加载代码/数据，`PT_DYNAMIC` 告诉动态链接器 `rtld-elf` 怎么修补重定位）。

### 7.2 LLD 的 `.crypdom_meta` 归并算法（`lld/ELF/CrypDomSection.cpp`, 263 行）
由于进程主密钥 `SKEY` 是在**每次程序启动时由内核随机生成**的，编译器在编译期并不知道运行时的密钥是什么——因此，全局变量（如 `demo.c` 中的 `g_head` 和函数指针表）不可能在编译期就加密好，只能由编译器+链接器打包一份**“加密施工图纸”**放进 ELF 文件，程序一启动就由 FreeBSD 动态链接器 `rtld-elf` 按图纸原地加密！

LLD 的 `mergeCrypDomMetaSections()` 算法：
1. 收集所有输入 `.o` 文件中的 `.crypdom_meta` 节及其重定位表；
2. 为所有受保护的全局对象分配连续的全局 `objId`（`1..idCount`），并解析每条记录对应的字段虚拟地址 `fieldVA`（存成相对 `PT_CRYPDOM_META` 头地址的相对偏移 `relAddr = fieldVA - hdrVA`，天生支持 PIE/ASLR 地址随机化！）；
3. 自动检测只读段与 TLS：
   - 若目标字段位于无 `SHF_WRITE` 标志的输出节（如 `.rodata` 常量函数指针表），自动置位 **`kRecRo`** 标志；
   - 若目标符号是 `STT_TLS`（线程局部存储），直接写入 TLS 偏移量；
4. 输出标准化的 `PT_CRYPDOM_META`（即 ELF 中的 `.crypdom_header` 合成段，`48B` 头部 + `N × 24B` 记录数组）：

```
PT_CRYPDOM_META 二进制格式 (lld/ELF/CrypDomSection.cpp):
+-------------------------------------------------------------------+
| 48-Byte Header (crypdom_header_t):                                |
|   +0  magic (4B = "CRDM") | +4  version (4B = 1)                  |
|   +8  idCount (8B, 全程序需签发多少个全局对象 OID)                  |
|   +16 got_off (8B = 0)    | +24 got_cnt (8B = 0, 已统一合入 records)|
|   +32 rec_off (8B = 48)   | +40 rec_cnt (8B, 下方记录总条数 N)      |
+-------------------------------------------------------------------+
| Record[i] (24 Bytes / 条，从编译期 32B 压缩合并而来):               |
|   +0  relAddr  (8B, 相对头部的有符号偏移 fieldVA - hdrVA；TLS存偏移) |
|   +8  objId    (4B, 所属对象全局 OID 索引; 0=PC/GOT, ~0=TLS)        |
|   +12 targetId (4B, 初值指向目标全局 OID; 0=NULL, ~0=FUNC, ~1=RAW)  |
|   +16 fid (1B) | +17 formR (1B) | +18 flags (2B, 0x0001=kRecRo只读) |
|   +20 count    (4B, 连续同构 8B 槽位数量，游程压缩数组元数据!)        |
+-------------------------------------------------------------------+
```

> [!IMPORTANT]
> **误解澄清：新版本 `PT_CRYPDOM_META` 真的比老版本膨胀了吗？恰恰相反——整体反而更紧凑了！**
> 很多人第一眼看到单条 Record 是 `24B`（而老版本 `.sig_header_single` 是 `16B`），会以为膨胀了 50%，其实对照老版本 `lld/ELF/SigModeSection.cpp` 源码就会发现真相正好相反：
> 1. **头部大幅缩水 3.1×**：老版本 `.sig_header` 高达 **152 字节**（6 个 8B 计数器 + 1 个保留槽 + 10 个 8B 段偏移 + 2 个 GOT 字段），新版本精简为 **48 字节**（且 `got_off/got_cnt` 直接清零，连 `.crypdom_got` 都统一进了同一张 `records` 表，不再维护多套段结构！）；
> 2. **单条多出的 8 字节换来了“十表合一”+ 游程压缩**：老版本 `.sig_header_single` 的 `16B`（`addr(8)+DataID(4)+PointToID(4)`）只够表达单个指针，**既装不下 `FID` 和 `formR`，也装不下 `kRecRo` 只读标记和数组 `count`**——因此老版本遇到数组就得另建 `.sig_header_contig_same`（同样是 **24B/条**！）、遇到 GOT 又另建 `.sig_got`（同样 **24B/条**！），再外挂独立 ID 数组和跨文件符号字符串表；新版本用 `24B` 里多出的 8 字节（`fid(1) + formR(1) + flags(2) + count(4)`）把老版本的 10+ 种段合而为一：一个含 1,000 个元素的全局指针数组在新版本只占 **1 条 24B 记录（`count=1000`）**！
> 3. **为什么 `.o` 文件里是 32B，最终可执行文件是 24B？** `.o` 里每条 32B 是因为暂存了 3 个 64-bit 重定位地址（`field_addr`、`owner_sym`、`target_sym`）来省掉符号字符串表；LLD 链接完把 2 个 8B 符号指针压成了 2 个 4B 整数（`objId` + `targetId`），最终落盘到 ELF 里就只剩 24B/条，且 `rtld-elf` 加载器只需写一个单层 `for` 循环就能完成全部全局加密初始化！

### 7.3 Demo 演进（第 8 步）：`demo` 可执行文件启动那一刻发生了什么？
1. FreeBSD 内核加载 `demo` ELF，为进程生成随机 128-bit `SKEY`，开启 `CDCSR.EN=1`；
2. `rtld-elf` 找到 `PT_CRYPDOM_META`，看到 `g_head` 对应的那条 24B 记录（`objId=1, targetId=0, fid=2, formR=1, count=1`）：
   - 先把相邻的 `kRecRo` 只读页合并为单次 `mprotect(PROT_READ|PROT_WRITE)`；
   - 为 `objId=1` 执行 `setoid` 签发随机 25-bit OID，再用 `sf.c` 把 `g_head` 的初值 `NULL` 加密写入内存，同时把带 OID 的 `g_head` 地址加密填进 `.crypdom_got`；
   - 恢复只读页权限，跳入 `main()`！
   - 而 `g_done_count` 不在任何记录里，启动零开销，运行期直接普通 `lw/sw`！

---

## 第 8 章：编译器全栈模块速查表

| 阶段 | 核心文件 | 核心数据结构 / 算法 | 解决的关键问题 |
| :--- | :--- | :--- | :--- |
| **前端 AST** | `CrypDomUtils.h`, `Attr.td`, `SemaType.cpp` | `__raw`/`__rand`, `classifyScalar` | 精准区分指针(`r=1`)、敏感数据(`r=0`)与普通数据，按角色/字段分配 3-bit `FID` |
| **IR 生成** | `CGCrypDom.cpp` (1,401 LoC) | `!crypdom` 元数据、`ProtectedSlot`、`hasTrailingFlexibleArray` | 抢救不透明 `ptr` 丢失的 C 类型；字段级 `memcpy`；单遍 `calloc→malloc` 与柔性数组安全初始化 |
| **中端 Lower** | `RISCVCrypDomEarlyLower.cpp` (2,267 LoC), `IntrinsicsRISCVXCrypDom.td` | 两阶段 Lower (`Mem2Reg → Early → -O2 → Late → EarlyCSE`)、`MemoryLocation`、`InlineCost` | 完整保留 `-O2` 优化；消除非逃逸局部指针开销；选择性 `.crypdom_got`；冷路径 `setoid` 与常量 GEP 下沉 |
| **指令选择** | `RISCVInstrInfoXCrypDom.td`, `ISelDAGToDAG`, `RISCVFoldMemOffset.cpp` | `simm12_lsb000` 位域压缩、DAG + MIR 双层偏移折叠 | 32 位定长编码同时容纳 9-bit 8B 偏移与 3-bit `FID`；消除大量 `addi` 地址计算 |
| **Pre-RA 分析** | `RISCVCrypDomVRegClassifier.cpp` (876 LoC) | 3 态单调格 `{PlainData, RandData, DomPtr}` + 反向指针需求推断 | 精准实现 `-mcrypdom-spill=ptr-only`，普通变量零加密溢出，间接调用返回值不丢 `ShadowReg` |
| **栈帧生成** | `RISCVFrameLowering.cpp` (+298 LoC) | 三档序言/尾声（叶函数跳过 / `ra-only` / `calleesave`） | 大幅降低函数调用开销与 `.text` 膨胀 |
| **Post-RA 调度** | `RISCVCrypDomPostRASched.cpp` (394 LoC) | Phase A（向上提拉 `lf`）+ Phase B（向后借调纯 ALU）+ `MIRVerifier` | 隐藏 1~3 周期 QARMAv2 解密延迟，且对 `raw` 零侵入、不破坏紧凑循环 |
| **链接器** | `lld/ELF/CrypDomSection.cpp` (263 LoC) | `.crypdom_meta` → `PT_CRYPDOM_META`（48B 头 + 24B/记录） | 跨 TU 合并全局加密元数据，自动标记只读段 `kRecRo` 与 TLS 偏移 |
