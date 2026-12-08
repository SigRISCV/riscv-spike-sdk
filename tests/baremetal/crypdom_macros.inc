/*
 * CrypDom ISA (xcrypdom0p1) assembler macros using .insn directives.
 * Exact bit-level match to docs/crypdom-isa-spec.md.
 */

.equ CSR_MKEYL,        0x7f0
.equ CSR_MKEYH,        0x7f1
.equ CSR_SKEYL,        0x5f0
.equ CSR_SKEYH,        0x5f1
.equ CSR_CD_PC_SR,     0x5f2
.equ CSR_CDCSR,        0x5f3
.equ CSR_CD_EXIT_PC,   0x5f4
.equ CSR_CD_PRNG0,     0x5f5
.equ CSR_CD_PRNG1,     0x5f6
.equ CSR_CD_PRNG2,     0x5f7
.equ CSR_CD_PRNG3,     0x5f8
.equ CSR_CD_GPR_SR0,   0x5d0
.equ CSR_CD_GPR_SR1,   0x5d1

.equ CAUSE_ILLEGAL_INST,     2
.equ CAUSE_MISALIGNED_LOAD,  4
.equ CAUSE_MISALIGNED_STORE, 6
.equ CAUSE_USER_ECALL,       8
.equ CAUSE_CRYPDOM_FAULT,    24

.equ FID_D,   0
.equ FID_CP,  1
.equ FID_DP,  2
.equ FID_SP,  3
.equ FID_CS,  4
.equ FID_GP,  5

.equ SR_VALID_BIT, (1 << 25)
.equ SR_OID_MASK,  ((1 << 25) - 1)

/* OPC_CUSTOM_0 = 0x0b: imm12 = ((off >> 3) << 3) | (fid & 7) */
.macro LF_D rd, off, rs1, fid
    .insn i 0x0b, 0, \rd, \rs1, ((\off & ~7) | (\fid & 7))
.endm

.macro LF_C rd, off, rs1, fid
    .insn i 0x0b, 1, \rd, \rs1, ((\off & ~7) | (\fid & 7))
.endm

.macro SF_D rs2, off, rs1, fid
    .insn s 0x0b, 2, \rs2, ((\off & ~7) | (\fid & 7))(\rs1)
.endm

.macro SF_C rs2, off, rs1, fid
    .insn s 0x0b, 3, \rs2, ((\off & ~7) | (\fid & 7))(\rs1)
.endm

/* OPC_CUSTOM_2 = 0x5b */
.macro SETOID rd, rs1
    .insn r 0x5b, 0, 0x00, \rd, \rs1, x0
.endm

.macro RSTOID rd, rs1
    .insn r 0x5b, 0, 0x01, \rd, \rs1, x0
.endm

.macro CALLEESAVE seq, off, rs1
    .insn i 0x5b, 2, x\seq, \rs1, \off
.endm

.macro CALLEERESTORE seq, off, rs1
    .insn i 0x5b, 3, x\seq, \rs1, \off
.endm

.macro SWITCHS rd, rs1, rs2
    .insn r 0x5b, 4, 0x00, \rd, \rs1, \rs2
.endm

.macro CRYPDEBUG rd, rs1, imm
    .insn i 0x5b, 7, \rd, \rs1, \imm
.endm

/* Helper macros for tests */
.macro GET_SR rd, rs1
    CRYPDEBUG \rd, \rs1, 3
.endm

.macro GET_PC_SR rd
    CRYPDEBUG \rd, x0, 4
.endm

.macro EXIT_CODE code
    li a0, \code
    CRYPDEBUG x0, a0, 5
.endm

/* Assert reg1 == reg2, else fail with test_id */
.macro ASSERT_EQ r1, r2, tid
    beq \r1, \r2, 1f
    EXIT_CODE \tid
1:
.endm

.macro ASSERT_NE r1, r2, tid
    bne \r1, \r2, 1f
    EXIT_CODE \tid
1:
.endm

/*
 * Expect a synchronous trap with mcause == expected_cause on the very next
 * 4-byte instruction. Uses M-mode trap handler via expected_cause variable in
 * RAM (pointed to by tp, which is preserved across tests).
 * Layout at tp (trap_state):
 *   0(tp): expected_cause (0 = unexpected trap -> fail!)
 *   8(tp): last_cause
 *  16(tp): trap_hit_flag
 */
.macro EXPECT_TRAP cause, tid
    li t6, \cause
    sd t6, 0(tp)
    sd x0, 16(tp)
.endm

.macro CHECK_TRAP_HIT cause, tid
    sd x0, 0(tp)
    ld t6, 16(tp)
    beqz t6, 99f
    ld t6, 8(tp)
    li t5, \cause
    bne t6, t5, 99f
    j 98f
99:
    EXIT_CODE \tid
98:
.endm
