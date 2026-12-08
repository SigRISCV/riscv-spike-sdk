# Phase 1 技术教程：QARMAv2-64、QEMU 硬件参考模型、OpenSBI 与 GDB 重构

> 对应里程碑：**M1 + M2 + M3（Phase 1）**
> 涉及仓库：`repo/opensbi`、`repo/qemu`、`repo/gdb`、`riscv-spike-sdk-new`（均在 `crypdom` 分支）

---

## 1. 相对旧版 `SigRISCV` 的核心架构与工程跃迁

### 1.1 密码引擎升级：从 QARMA-64 (64-bit tweak) 到标准 QARMAv2-64-128 (128-bit tweak)
- **旧版实现**：使用 QARMAv1-64，仅支持 64-bit tweak（`24-bit OID | 40-bit VA`），轮数硬编码 `QARMA_ROUND=7`，且在 `overhead` 分支里直接写 `return plain;` 注释掉密码计算。
- **新版设计**（[docs/ref/qarmav2.h](../../docs/ref/qarmav2.h)）：
  - 实现 Avanzi et al. (*IACR ToSC 2023*) 的标准 **QARMAv2-64-128**，完整支持 128-bit Key 与 128-bit Tweak。
  - 将 68-bit 两级域上下文 `(r:1 || OID:25 || FID:3 || VA:39)` 无损零扩展编码进 128-bit tweak，实现对象隔离（OID）、字段隔离（FID）、形态隔离（`r=0/1`）和地址绑定（VA）四重密码绑定。
  - 同一份代码通过运行时参数 `crypdom-rounds=9|6|3` 切换 3/2/1-cycle 对应的轮数配置，并通过官方 CLAASP/IACR KAT 测试向量（`r=4 -> 0x2cc660354929f2ca`、`r=9 -> 0xd459510ab82c66fc`）及 30 万次随机加解密验证（单比特翻转平均汉明距离 32.0 / 64 bit）。

### 1.2 QEMU TCG 工程技术：零 `overhead` 分支、无分支内联传播与全指令覆盖
1. **运行时可配扩展（替代编译宏 + 分叉分支）**：
   - 将 `xcrypdom` 注册为 QEMU 标准 vendor extension（`-cpu rv64,xcrypdom=true,crypdom-rounds=9,crypdom-bypass-cipher=false,crypdom-seed=42,crypdom-trace-faults=true`），不再需要 `TARGET_SIGRISCV` 宏或单独的 `overhead` 分支。
2. **统一写回拦截 + 无分支 TCG `movcond`（替代高频 C helper 调用）**：
   - 旧版在大量普通指令里调用 `gen_helper_sigriscv_set_gpr_id` / `propagate_id`，既易漏掉指令又拖慢仿真速度。
   - 新版在 `translate.c` 中统一拦截 `gen_set_gpr` 与 `gen_set_gpri`（覆盖整个 RV64GC + B + F/D 的全部整数写回），在 `priv == PRV_U` 下用 4 条无分支 TCG 指令（`ld cdcsr -> andi EN -> movcond -> st gpr_sr`）实现：`CDCSR.EN == 1` 时清零目标 `ShadowReg`，`CDCSR.EN == 0` 时原地冻结不动！
   - 仅在 `trans_addi`、`trans_add`、`trans_sub`、`trans_auipc`、`gen_jal`、`trans_jalr` 6 处做精确传播（且因为 QEMU 的 `insn16.decode` 将 `C.ADDI`/`C.MV`/`C.ADD`/`C.SUB`/`C.LI`/`C.JR`/`C.JALR` 全部展开到 RVI `trans_*`，**全部 RVC 压缩指令自动 100% 覆盖**）。
   - **细节避坑**：在 `trans_addi`/`trans_add`/`trans_sub` 中，必须在调用 `gen_arith_*` **之前**先把源 `sr1/sr2` 读入 TCG 临时变量，防止 `rd == rs1` 时被 `gen_set_gpr` 提前清零。
3. **硬件安全不变量严格落地**：
   - **随机 PRNG 替代顺序计数器**：片上 `xoshiro256**` 采样 `OID ∈ [1, 2^25 - 1]`，永久保留 `OID = 0` 为无效。
   - **规范 `NULL` vs `rtld` `oid_pool` 句柄的数学互斥**：
     - 规范 `NULL`：`GPR=0, SR=(V=0, OID=0)` -> `SF.C` 打包为 `0`，`LF.C` 解密后 `OID==0` 保持 `V=0`，因此 `NULL + offset` 必然触发 `CAUSE_CRYPDOM_FAULT (24)`。
     - `rtld` `oid_pool` 句柄：`SETOID rd, x0` -> `GPR=0, SR=(V=1, OID!=0)` -> `SF.C` 打包为 `(OID << 39) != 0`，`LF.C` 精确恢复 `(V=1, OID)`，为 Phase 2 用户态零 CSR 泄露全局初始化铺平道路。
   - **彻底废弃 `ENCMAP` 与 `HASHSIG` CSR**：
     - `CALLEESAVE` / `CALLEERESTORE` 不碰任何全局 CSR；加密存储 `V`-bitmap（`FID=F_CS, r=0`），恢复时强制校验 `(vmap >> n) == 0`（提供 51-bit 隐式防篡改认证），并在全部寄存器加载完毕后才原子写回（保证 `rs1 == s0` 自恢复与缺页异常原子性）。
     - `SWITCHS` 仅使用 `CD_EXIT_PC`（8 字节）+ `CDCSR.EN`（1 bit），单周期完成，完美支持正常调用、尾调用（`rs2 = ra`）与 `__raw` 外部回调。
   - **严格 8 字节对齐与自定义异常委托**：
     - 非 8B 对齐的 `LF/SF/CALLEE*` 立即触发标准 `CAUSE_MISALIGNED_LOAD (4)` / `CAUSE_MISALIGNED_STORE (6)`。
     - 在 QEMU `DELEGABLE_EXCPS` 与 OpenSBI `delegate_traps()` 中共同开启 `1ULL << 24`（`CAUSE_CRYPDOM_FAULT`），确保用户态 CrypDom 违规可直达 FreeBSD S-mode 陷阱处理程序。

### 1.3 GDB 自定义操作数反汇编技术
- 在 `opcodes/riscv-dis.c` 的 `case 'X':`（Vendor 扩展操作数框架）下新增 `case 'd':`（`Xdi`/`Xds` 打印 9-bit 8 字节缩放偏移，`Xdf`/`Xdg` 打印 3-bit FID，`Xdq` 打印 5-bit `seq`），使得 `lf.d t0, -8(s2), 7`、`calleesave 20, 0(s5)` 及全部 43 个 CrypDom CSR 都能以与论文完全一致的助记符清晰反汇编。

---

## 2. Phase 1 自动化验收门禁汇总

1. **M1（QARMAv2-64 + OpenSBI）**：
   - `tests/qarmav2_test.c`：官方 `r=4`、`r=9` KAT 向量逐比特一致 + 30 万次随机加解密与单 bit 翻转扩散测试全绿。
   - `fw_jump.elf`（`CRYPDOM=y`）：在 QEMU `-cpu rv64,xcrypdom=true` 下成功完成 `crypdom_mkey_init()`，打印 `Boot HART MEDELEG: 0x0000000001f4b509`（bit 24 已委托），并成功引导 FreeBSD 16.0。
2. **M2 + M3（QEMU 全部 9 指令 + GDB 反汇编）**：
   - `tests/baremetal/run_baremetal.sh`：89 项自检断言（覆盖 CSR 权限、M-mode `MKEY`、`SETOID`/`RSTOID`、RVI/RVC 传播与清零、越界算术隔离、`LF/SF` 偏移/FID/形态/地址隔离、规范 `NULL`、`oid_pool` 句柄、严格 `V` 与 8B 对齐异常、`CALLEESAVE`/`CALLEERESTORE` 混合恢复与自恢复、51-bit `V`-bitmap 篡改检测、`SWITCHS` 常规/尾调用及 `__raw` 回调）在 `crypdom-rounds=9/6/3` 三种配置下 **100% 全部通过**。
   - GDB `objdump` 反汇编验证全部 10 个指令助记符及关键 CSR 均正确解码。
