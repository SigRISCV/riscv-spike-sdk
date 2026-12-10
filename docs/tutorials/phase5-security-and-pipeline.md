# Phase 5 技术复盘：全栈安全评测（RIPE / NIST Juliet / 架构攻防）与 `calleerestore` 流水线设计

## 1. 相比旧版 SigRISCV 的安全能力跃升

| 安全维度 | 旧版 SigRISCV | 新版 CrypDom (`crypdom`) | 关键设计原因 |
|---|---|---|---|
| **RIPE 空间攻击 (550 项)** | 550/550 拦截（源码需 14 处 `__raw`） | **550/550 拦截（0 处 `__raw`）** | 隐式 `V` 位 + 栈帧 `setoid` + `switchs` |
| **RIPE `longjmp` 攻击 (300 项)** | **0/300（全部可绕过）** | **300/300 全部拦截** | `libcrypdom/setjmp_wrap.c` 用 `sf.c`/`lf.c` 保护 `jmp_buf` 寄存器与 `ra` |
| **NIST Juliet 时间安全 (368 项)** | 368/368（`CWE-415/416/562`） | **368/368 全部拦截，`good` 368/368 零误报** | 每次 `malloc` 与栈帧入口独立采样 25-bit OID |
| **跨字段类型混淆 (Cross-FID)** | 不支持（无 FID） | **100% 拦截 (`T6`)** | 3-bit Role FID 混入 QARMA-64 Tweak (`FID_CP != FID_DP`) |
| **EA 密文重放 (EA-Tweak Replay)** | 仅依赖地址（无 FID） | **100% 拦截 (`T7`)** | 64-bit 有效地址 EA 混入 QARMA-64 Tweak |
| **密文数据机密性 (`__rand`)** | 未实现 | **100% 保护 (`T3b`, `T10`)** | `sf.d`/`lf.d` 对 `__rand` 变量进行 QARMA-64 加密 |

## 2. 安全评测中由硬件直接捕获的真实编译器 Bug（`-O0 %retval`）

在运行 368 个未修改的 NIST Juliet `good` 用例时，18 个 `CWE416_Use_After_Free__return_freed_ptr_01..18-good` 在 `-O0` 下触发了硬件 `CrypDomFault`（`cause=0x18`，`sf.c source is non-null ordinary data (V==0)`）。

- **根因**：在 `-O0` 下，对包含多条 `return` 语句且返回指针的函数，Clang 会在 `CGStmt.cpp`（`EmitReturnStmt` / `EmitReturnOfRValue`）和 `CGCall.cpp`（`EmitFunctionEpilog`）中直接对隐式栈槽 `%retval` 生成裸 `Builder.CreateStore` / `Builder.CreateLoad`，绕过了 `EmitStoreOfScalar` / `EmitLoadOfScalar`，导致没有挂上 `!crypdom.ptr` 元数据。指针经普通 `sd`/`ld` 往返一次后，硬件 `V=1, OID` 被清除为 `V=0`。
- **修复**：在 `CGStmt.cpp`（3 处 `ReturnValue` store）和 `CGCall.cpp`（1 处 `ReturnValue` load）统一调用 `crypdom_cg::decorateCrypDomStore` / `decorateCrypDomLoad`（9 行代码），修复后 368/368 `good` 与 432/432 M8 全配置 100% 通过。
- **启示**：CrypDom 硬件对 `sf.c` 强制校验非空源操作数必须满足 `V==1`，不仅阻止了攻击者伪造指针，还在开发期充当了极严格的"类型流不变量断言器"。

## 3. 编译器 Typed `memcpy` 展开 vs 攻击者原始字节重放

测试 `T7_ea_tweak_replay` 时，最初用 `memcpy(&arr[1], &arr[0], sizeof(void(*)(void)))` 模拟密文重放，结果编译出的指令竟然是 `lf.c 0(a1), 1` + `sf.c 8(a1), 1`——这反过来证明了 CrypDom 编译器对合法类型化 `memcpy` 能自动完成"按原 EA 解密 → 按新 EA 重加密"的语义等价搬运；而攻击者通过越界写/非类型化字节拷贝（`volatile uint8_t *`）直接搬运密文时，目的地址 EA 与 Tweak 不匹配，在目标槽解密时立即触发 `SIGSEGV`。

## 4. `calleerestore` 解密流水线末端 `temp` 锁存器设计（MinorCPU vs O3CPU）

- **核心思路**：`calleerestore` 的 `vmap`（`μop0`）与各寄存器（`μop1..N`）均经 II=1 流水线化 QARMA-64 解密（延迟 `L_dec`）。让 `μop1..N` 在拿到 L1D 数据后**直接投机进入 QARMA**（原始 64-bit 值走并行移位旁路），当 `μop1` 在 `T + L_dec + 1` 离开 QARMA 时，`μop0` 已于 `T + L_dec` 提前 1 拍写入 `temp_vmap`，末端 2:1 MUX 直接选路写回，消除 `2·L_dec` 气泡实现稳定 **1 μop/cycle**。
- **`MinorCPU` 安全要点**：使用**纯微架构级（非 CSR）、带 `macro_id` 标签**的 `temp_vmap`；配合 `IsDelayedCommit`（中断只在宏指令边界响应）、Squash 清零、跨行 L1D Miss 末端等待、以及不改写 `sp` 带来的跨页异常 100% 幂等重放。
- **`O3CPU` 安全要点**：单一全局 `temp` 在多条在途 `calleerestore`、L1D 乱序命中/重放和投机冲刷下会互相污染；应升级为 **Rename 分配、Commit/Squash 回收的 4 项 × 13-bit `vmap_buf[tag]`**（或直接绑定重命名物理寄存器 `P_vmap`），兼具 1 μop/cycle 吞吐与 100% 精确回滚。
