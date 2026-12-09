# CrypDom Architecture & System Specification (v1.0)

> **Single Source of Truth** for all CrypDom components in `riscv-spike-sdk-new` (`crypdom` branch):
> QEMU, gem5 (Atomic / TimingSimple / MinorCPU / O3CPU), OpenSBI, FreeBSD 16.0 (kernel + `rtld-elf`), LLVM 22 / Clang / LLD, and GDB.

---

## 1. Architectural Parameters & Naming

| Parameter | Value | Notes |
| :--- | :--- | :--- |
| Base Architecture | **RV64GC (Sv39)** | 39-bit canonical user VA `[38:0]`, 25 unused upper bits `[63:39]` |
| ISA Extension Name | **`xcrypdom0p1`** | `-march=rv64imafdc_zifencei_zicsr_xcrypdom0p1` |
| Compiler Flags | `-fcrypdom` / `-mcrypdom` | Switches: `-mcrypdom-spill={ptr-only\|all}`, `-mcrypdom-protect-data={rand-only\|all-64bit}`, `-mcrypdom-fid-mode={role\|per-field\|off}` |
| Object Domain ID (`OID`) | **25 bits** (`[24:0]`) | `OID = 0` is **RESERVED INVALID**. Valid OIDs sampled uniformly from `[1, 2^25 - 1]` |
| Shadow Register (`ShadowReg`) | **26 bits** (`V:1 \|\| OID:25`) | Paired with `x1..x31` and `PC` (`32 × 26 bits = 104 bytes` per hart). `x0` is hardwired `(0, 0)` |
| Field Domain ID (`FID`) | **3 bits** (`0..7`) | Encoded in `imm[2:0]` of `LF.D/LF.C/SF.D/SF.C` |
| Form Indicator (`r`) | **1 bit** (`0` or `1`) | `r = 0`: ordinary data (`LF.D/SF.D`); `r = 1`: `DomPtr` (`LF.C/SF.C`) |
| Block Cipher | **QARMAv2-64-128** | 64-bit block, 128-bit key `K`, 128-bit tweak `κ_r`, configurable rounds `r ∈ {9, 6, 3}` (20/14/8 S-box layers -> 3/2/1-cycle in gem5) |
| Custom Exception Code | **`CAUSE_CRYPDOM_FAULT = 24`** | Delegated from M-mode to S-mode via `medeleg`; mapped by FreeBSD to `SIGSEGV` (`SI_CRYPDOM_FAULT`) |
| Alignment Enforcement | **Strict 8-byte alignment** | `LF.*`/`SF.*` with `(ea & 0x7) != 0` raise `CAUSE_MISALIGNED_LOAD` (4) / `CAUSE_MISALIGNED_STORE` (6) |

### 1.1 ShadowReg Invariants
- Bit 25 = `V` (VALID), Bits `[24:0]` = `OID`.
- **Invariant 1**: `V == 0` implies `OID == 0`.
- **Invariant 2**: `V == 1` implies `OID != 0` (`1 <= OID <= 0x1FFFFFF`).
- **Invariant 3**: `x0` always reads `(V=0, OID=0)`; writes to `x0` and `ShadowReg[x0]` are discarded.
- **Invariant 4**: `ShadowRegs` are completely inaccessible to user-mode instructions.

---

## 2. Privileged CSR Map

All CrypDom CSRs are privileged and trap with **Illegal Instruction** if accessed from U-mode.
Notice: **NO `ENCMAP` CSR and NO `HASHSIG` CSR exist** (eliminating pipeline/O3CPU serialization hazards).

| CSR Addr | Name | Priv | Width | Description |
| :--- | :--- | :--- | :--- | :--- |
| `0x7f0` | `MKEYL` | M | 64 | M-mode master wrapping key low (initialized by OpenSBI on cold boot) |
| `0x7f1` | `MKEYH` | M | 64 | M-mode master wrapping key high |
| `0x5d0` | `CD_GPR_SR0` | S/M | 26 | Hardwired zero (`x0` ShadowReg) |
| `0x5d1..0x5ef` | `CD_GPR_SR1..31` | S/M | 26 | ShadowReg `(V << 25) \| OID` for `x1..x31` (context switch / `ptrace` save/restore) |
| `0x5f0` | `SKEYL` | S/M | 64 | Per-process 128-bit user key `K` low |
| `0x5f1` | `SKEYH` | S/M | 64 | Per-process 128-bit user key `K` high |
| `0x5f2` | `CD_PC_SR` | S/M | 26 | `PC` ShadowReg `(V << 25) \| OID` (used by `AUIPC`/`JAL` and GOT/global PC-relative access) |
| `0x5f3` | `CDCSR` | S/M | 64 | Control CSR: `bit 0 = EN` (1: CrypDom active in U-mode, 0: frozen/disabled); `bits [7:4] = ROUNDS` (RO: 9, 6, or 3) |
| `0x5f4` | `CD_EXIT_PC` | S/M | 64 | Return PC recorded by `SWITCHS` (only 8 bytes of state for external-library boundary) |
| `0x5f5..0x5f8` | `CD_PRNG0..3` | S/M | 64×4 | On-chip `xoshiro256**` PRNG state for `SETOID` (seeded by kernel at boot/`exec`; deterministic seed option in simulators) |

---

## 3. Exact 9-Instruction ISA Encoding (`xcrypdom0p1`)

All CrypDom instructions live exclusively inside RISC-V reserved custom opcodes **`OPC_CUSTOM_0` (`0x0B`)** and **`OPC_CUSTOM_2` (`0x5B`)**, guaranteeing zero conflict with any standard RISC-V extension.

### 3.1 Field-Domain Access Instructions (`OPC_CUSTOM_0 = 0b0001011 = 0x0B`)

| Mnemonic | Format | `funct3` | `imm[11:3]` | `imm[2:0]` | Semantics |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `lf.d rd, off(rs1), fid` | I-type | `000` | `SEXT(off >> 3)` (9b) | `fid` (3b) | Load & decrypt 64-bit ordinary data (`r=0`), clear `SR[rd] = (0,0)` |
| `lf.c rd, off(rs1), fid` | I-type | `001` | `SEXT(off >> 3)` (9b) | `fid` (3b) | Load & decrypt 64-bit `DomPtr` (`r=1`), unpack `OID` & `A`, set `V=1` (or `(0,0)` if `OID==0`) |
| `sf.d rs2, off(rs1), fid` | S-type | `010` | `SEXT(off >> 3)` (9b) | `fid` (3b) | Verify `V[rs2]==0`, encrypt 64-bit ordinary data (`r=0`), store |
| `sf.c rs2, off(rs1), fid` | S-type | `011` | `SEXT(off >> 3)` (9b) | `fid` (3b) | Verify `V[rs2]==1` (or canonical null `0`), pack `(OID, A)`, encrypt (`r=1`), store |

- **Effective Address**: `ea = GPR[rs1] + (SEXT9(imm[11:3]) << 3)` -> covers signed offsets `[-2048, +2040]` in 8-byte steps.
- **Assembly Syntax**:
  - `lf.d rd, off(rs1), fid` (where `off` is a multiple of 8 in `[-2048, 2040]`, `fid` in `0..7` or symbolic aliases `F_D..F_GP`).
  - `sf.d rs2, off(rs1), fid`, `lf.c rd, off(rs1), fid`, `sf.c rs2, off(rs1), fid`.

### 3.2 Domain Management & Call-Boundary Instructions (`OPC_CUSTOM_2 = 0b1011011 = 0x5B`)

| Mnemonic | Format | `funct7` | `funct3` | Fields | Semantics |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `setoid rd, rs1` | R-type | `0000000` | `000` | `rs2 = x0` | `GPR[rd] = GPR[rs1]`; sample random `oid ∈ [1, 2^25-1]`, `SR[rd] = (1, oid)` |
| `rstoid rd, rs1` | R-type | `0000001` | `000` | `rs2 = x0` | `GPR[rd] = GPR[rs1]`; `SR[rd] = (0, 0)` |
| `calleesave seq, off(rs1)` | I-type | — | `010` | `rd = seq[4:0]` | Encrypt & save `V`-bitmap (`F_CS, r=0`) at `ea0 = rs1 + off`, and each callee-saved reg (`F_CS, r=V_i`) at `ea0 + 8*(i+1)` |
| `calleerestore seq, off(rs1)` | I-type | — | `011` | `rd = seq[4:0]` | Decrypt `V`-bitmap at `ea0`, verify `vmap[63:13] == 0`, restore each callee-saved reg & `SR` |
| `switchs rd, rs1, rs2` | R-type | `0000000` | `100` | — | If U-mode & `CDCSR.EN==1`: `CD_EXIT_PC = (rs2==x0 ? pc+4 : GPR[rs2])`, `CDCSR.EN = 0`; execute `jalr rd, 0(rs1)` |
| `crypdebug rd, rs1, imm` | I-type | — | `111` | Simulator-only | Debug helper (`imm=0..5`, never emitted by production compiler) |

#### `CALLEESAVE` / `CALLEERESTORE` `seq[4:0]` Encoding
- `has_ra = (seq >> 4) & 1`
- `s_count = seq & 0xF` (`0 <= s_count <= 12`; invalid if `s_count > 12 || (!has_ra && s_count == 0)` -> Illegal Instruction).
- Ordered register list `R[0..N-1]` (`N = has_ra + s_count <= 13`):
  - If `has_ra`: `R[0] = x1 (ra)`, followed by `s0 (x8), s1 (x9), s2..s11 (x18..x27)` up to `s_count`.
  - If `!has_ra`: `s0..s(s_count-1)`.
- Stack slot layout (all 8-byte aligned; `(ea0 & 7) != 0` raises misalignment fault):
  - `ea0 = GPR[rs1] + SEXT12(imm12)` holds the **encrypted 64-bit `V`-bitmap** (`bit k` = `V` bit of `R[k]` for `0 <= k < N`; bits `[63:N]` MUST be `0`).
  - `ea0 + 8 * (k + 1)` holds encrypted `R[k]` under `r = V(R[k])`, `OID = OID[rs1]`, `FID = F_CS (4)`.
- **51-bit Implicit Integrity Authentication**: On `CALLEERESTORE`, after decrypting `vmap` from `ea0` under `(r=0, OID[rs1], F_CS, ea0)`, hardware verifies `(vmap >> N) == 0`. Any non-zero bit immediately raises **`CAUSE_CRYPDOM_FAULT (24)`**.
- **CSR-Free Microarchitecture (O3CPU Native)**: `CALLEESAVE` / `CALLEERESTORE` do NOT read or write any architectural CSR! In gem5, `CALLEERESTORE` loads `vmap` into an internal renamed micro-register `Ureg0`, and the register-restore micro-ops take `Ureg0` as a normal renamed source operand.

---

## 4. 3-bit Field Domain ID (FID) Table (Paper Table 4)

| Code (`f`) | Symbol | Usage |
| :--- | :--- | :--- |
| `000` (`0`) | `F_D` | Annotated 64-bit sensitive data fields (`__rand`) and internal metadata |
| `001` (`1`) | `F_CP` | Function entry addresses and code pointer fields |
| `010` (`2`) | `F_DP` | Structure or data object pointer fields (including `void *`) |
| `011` (`3`) | `F_SP` | Compiler-generated temporary register spill slots |
| `100` (`4`) | `F_CS` | Callee-saved register save areas & `V`-bitmap in stack frames |
| `101` (`5`) | `F_GP` | Global Offset Table (GOT) pointer entries |
| `110` (`6`) | `F_RSV0` | Reserved (available under `-mcrypdom-fid-mode=per-field`) |
| `111` (`7`) | `F_RSV1` | Reserved (available under `-mcrypdom-fid-mode=per-field`) |

---

## 5. Cryptographic Specification (QARMAv2-64-128)

- **Algorithm**: Standard **QARMAv2-64** with 128-bit key `K = (K1 || K0)` and 128-bit tweak `T = (T1 || T0)` (Avanzi, Banik, Dunkelman, Eichlseder, Ghosh, Nageler, Regazzoni, *IACR ToSC 2023*).
- **Key Selection**:
  - U-mode (`priv == PRV_U`): `K0 = SKEYL`, `K1 = SKEYH`.
  - S/M-mode (`priv != PRV_U`): `K0 = MKEYL`, `K1 = MKEYH` (used by OpenSBI & FreeBSD kernel to wrap secrets in memory).
- **128-bit Tweak Construction**:
  - `t_low[63:0]  = ((uint64_t)(oid & 0x1FFFFFFULL) << 42) | ((uint64_t)(fid & 0x7ULL) << 39) | (ea & 0x7FFFFFFFFFULL)`
  - `t_high[63:0] = ((uint64_t)(r & 0x1ULL) << 3) | ((uint64_t)(oid & 0x1FFFFFFULL) >> 22)`
  - Let's double-check bit positions of the 68-bit concatenated context `(r:1 || oid:25 || fid:3 || ea:39)`:
    - Bits `[38:0]`  (39 bits): `ea[38:0]`
    - Bits `[41:39]` (3 bits):  `fid[2:0]`
    - Bits `[66:42]` (25 bits): `oid[24:0]` -> bits `[21:0]` of `oid` occupy `t_low[63:42]` (22 bits), bits `[24:22]` of `oid` occupy `t_high[2:0]` (3 bits)
    - Bit  `[67]`    (1 bit):   `r` -> occupies `t_high[3]`
    - Bits `[127:68]` (60 bits): `0` (zero-extended)
  - Verification: `39 + 3 + 25 + 1 = 68 bits`. Zero overlap, lossless bijective encoding!
- **Round Configurations**:
  - `3-cycle`: `r = 9` (20 S-box layers — full QARMAv2-64-128 standard, 128-bit security)
  - `2-cycle`: `r = 6` (14 S-box layers — official pointer authentication / memory integrity recommendation)
  - `1-cycle`: `r = 3` (8 S-box layers — low-latency trade-off > 3-layer full diffusion)

---

## 6. Exact Execution Semantics & ShadowReg Propagation Rules

### 6.1 Privilege & Enable Matrix
- When `priv == PRV_U && CDCSR.EN == 1` (**Active CrypDom Mode**):
  - All `ShadowReg` propagation, `V`-bit checks, `SETOID`/`RSTOID`, `LF/SF`, `CALLEESAVE/CALLEERESTORE`, and `SWITCHS` are fully active.
- When `priv == PRV_U && CDCSR.EN == 0` (**Frozen / External Library / `__raw` Mode**):
  - **All `ShadowRegs` are frozen in place** (normal instructions do NOT modify any `ShadowReg`).
  - `SETOID`, `RSTOID`, `LF.*`, `SF.*`, `CALLEESAVE`, `CALLEERESTORE` execute as architectural faults (`CAUSE_CRYPDOM_FAULT`) if illegally invoked, EXCEPT `SWITCHS` which degrades to `jalr` without overwriting `CD_EXIT_PC`.
  - On any `JALR` (or `C.JR` / `C.JALR`) whose target PC equals `CD_EXIT_PC`: hardware restores `CDCSR.EN = 1` in 1 cycle!
- When `priv != PRV_U` (**S/M-mode Kernel & Firmware**):
  - Normal instructions do NOT modify U-mode `ShadowRegs`.
  - `LF.D` and `SF.D` use `MKEY` with `oid = 0` and bypass `V` checks (providing fast hardware-assisted kernel secret wrapping for `skey`, `ShadowRegs`, and signal frames!).

### 6.2 `LF.*` / `SF.*` Packing, Null Handling & Checks (U-mode, `EN == 1`)
- **Base Check** (all 4 instructions + `CALLEESAVE`/`CALLEERESTORE`):
  - If `(ea & 7) != 0` -> raise `CAUSE_MISALIGNED_LOAD` (4) / `CAUSE_MISALIGNED_STORE` (6).
  - If `SR[rs1].V == 0 || SR[rs1].OID == 0` -> raise **`CAUSE_CRYPDOM_FAULT (24)`**.
- **`SF.D rs2, off(rs1), fid`**:
  - If `SR[rs2].V != 0` -> raise **`CAUSE_CRYPDOM_FAULT (24)`**.
  - `M[ea] = QARMAv2_Enc(GPR[rs2], T(0, SR[rs1].OID, fid, ea), K)`.
- **`LF.D rd, off(rs1), fid`**:
  - `pt = QARMAv2_Dec(M[ea], T(0, SR[rs1].OID, fid, ea), K)`.
  - If `rd != x0`: `GPR[rd] = pt`, `SR[rd] = (0, 0)`.
- **`SF.C rs2, off(rs1), fid`**:
  - If `SR[rs2].V == 0`:
    - If `GPR[rs2] == 0`: `plain = 0` (canonical NULL pointer).
    - Else: raise **`CAUSE_CRYPDOM_FAULT (24)`** (forged non-null raw integer!).
  - Else (`SR[rs2].V == 1 && SR[rs2].OID != 0`):
    - `plain = ((uint64_t)SR[rs2].OID << 39) | (GPR[rs2] & 0x7FFFFFFFFFULL)`.
  - `M[ea] = QARMAv2_Enc(plain, T(1, SR[rs1].OID, fid, ea), K)`.
- **`LF.C rd, off(rs1), fid`**:
  - `pt = QARMAv2_Dec(M[ea], T(1, SR[rs1].OID, fid, ea), K)`.
  - `oid = (pt >> 39) & 0x1FFFFFFULL`; `addr = SEXT39(pt & 0x7FFFFFFFFFULL)`.
  - If `rd != x0`:
    - If `oid == 0` (canonical NULL or corrupted block with zero upper bits): `GPR[rd] = addr`, `SR[rd] = (0, 0)`.
    - Else: `GPR[rd] = addr`, `SR[rd] = (1, oid)`.

### 6.3 RVI / RVC ShadowReg Propagation Truth Table (U-mode, `EN == 1`)

| Instruction Family | Condition | Destination `SR[rd]` |
| :--- | :--- | :--- |
| `ADDI`, `C.ADDI`, `C.MV`, `C.ADDI16SP`, `C.ADDI4SPN` | Always (when `rs1 != x0`) | `SR[rd] = SR[rs1]` (note: `ADDI rd, x0, imm` / `C.LI` sets `(0, 0)` since `SR[x0]=(0,0)`) |
| `ADD`, `C.ADD` | `SR[rs1].V == 1 && SR[rs2].V == 0` | `SR[rd] = SR[rs1]` |
| `ADD`, `C.ADD` | `SR[rs1].V == 0 && SR[rs2].V == 1` | `SR[rd] = SR[rs2]` |
| `ADD`, `C.ADD` | Both `V == 0` OR both `V == 1` | `SR[rd] = (0, 0)` |
| `SUB`, `C.SUB` | `SR[rs1].V == 1 && SR[rs2].V == 0` | `SR[rd] = SR[rs1]` (pointer minus integer offset) |
| `SUB`, `C.SUB` | All other cases (including ptr − ptr!) | `SR[rd] = (0, 0)` |
| `AUIPC`, `JAL` (`rd != x0`) | Always | `SR[rd] = CD_PC_SR` |
| `JALR` (`rd != x0`) | Always | `SR[rd] = CD_PC_SR` |
| `SETOID` | Always (`rd != x0`) | `SR[rd] = (1, PRNG_nonzero_25b())` |
| `RSTOID` | Always (`rd != x0`) | `SR[rd] = (0, 0)` |
| `LF.C` | Always (`rd != x0`) | `(oid != 0) ? (1, oid) : (0, 0)` |
| `LF.D` | Always (`rd != x0`) | `(0, 0)` |
| All other int-writing instructions (`LUI`, `C.LUI`, `LD`/`LW`/`LH`/`LB`, `ADDW`/`ADDIW`/`SUBW`, `MUL`/`DIV`/`REM`, `AND`/`OR`/`XOR`/`SLL`/`SRL`/`SRA`, `SLT*`, `AMO*`, `FMV.X.*`, `FCVT.*`) | Always (`rd != x0`) | `SR[rd] = (0, 0)` |

---

## 7. ELF & Dynamic Linker (`PT_RISCV_CRYPDOM`) Metadata Format

- Program header type: `PT_RISCV_CRYPDOM = 0x70000010` (in `PT_LOPROC..PT_HIPROC`).
- Auxiliary vector entry: `AT_CRYPDOM_HEADER = 40` (FreeBSD `sys/sys/elf_common.h`, `AT_COUNT = 41`).
- Header struct `crypdom_header_t` (all offsets relative to header VA, PIE-safe):
  - `uint32_t magic` (`0x4D445243` = `"CRDM"`), `uint32_t version` (`1`)
  - `uint64_t id_count` (total unique global logical Object Domain IDs across linked `.o`s)
  - `uint64_t got_offset`, `uint64_t got_count`
  - `uint64_t record_offset`, `uint64_t record_count` (unified compact array of `crypdom_init_record_t`, replacing 10+ fragmented old `.sig_*` tables!)
- Each `crypdom_init_record_t` (24 bytes):
  - `int64_t  rel_addr` (offset from `crypdom_header` to target field address in `.data`/`.rodata`/`.got`/`.tdata`)
  - `uint32_t obj_id` (`0` = PC/GOT domain, `0xFFFFFFFF` = TLS domain, `1..id_count` = global object ID)
  - `uint32_t target_id` (`0` = NULL/data, `0xFFFFFFFE` = external `__raw`, `0xFFFFFFFF` = PC/code domain, `1..id_count` = pointee object ID)
  - `uint8_t  fid` (`0..7`), `uint8_t form_r` (`0` = `SF.D`, `1` = `SF.C`), `uint16_t flags`, `uint32_t count` (for contiguous same-ID arrays; `stride` = 8B)
- **U-mode Zero-CSR-Leak Initialization in `rtld-elf`**:
  - `rtld-elf` allocates a temporary `oid_pool` via `mmap`, tags `oid_pool` with `SETOID`, populates `oid_pool[1..id_count]` with `SETOID(0)` (packed `(oid << 39) != 0`, distinct from canonical NULL `0`), encrypts every record via `SF.C`/`SF.D` with its exact `(fid, form_r)`, then zeroes and `munmap`s `oid_pool`.

---

## 8. FreeBSD `ptrace` / GDB Regset Format

- ELF note type: `NT_RISCV_CRYPDOM = 0x902`.
- Struct `struct riscv_crypdom_regset`:
  - `uint32_t gpr_sr[32]` (`(V << 25) | OID`)
  - `uint32_t pc_sr`
  - `uint32_t reserved`
  - `uint64_t cdcsr`
  - `uint64_t cd_exit_pc`
