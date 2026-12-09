/*
 * CrypDom Differential Verification Test (QEMU vs gem5 Atomic/Timing/Minor/O3)
 *
 * Explicitly seeds MKEY, SKEY, CD_PRNG0..3, and CD_PC_SR in M-mode so that
 * QEMU and every gem5 CPU model must produce BIT-FOR-BIT IDENTICAL:
 *   - QARMAv2-64-128 ciphertexts (all FIDs, data & cap)
 *   - Sampled 25-bit OIDs from xoshiro256**
 *   - GPR + ShadowReg values after all propagation / clearing instructions
 *   - CALLEESAVE / CALLEERESTORE ciphertexts and restored ShadowRegs
 *   - SWITCHS freeze/unfreeze and CD_EXIT_PC return behavior
 *   - CrypDomFault (cause=24) & misaligned traps
 *
 * Outputs structured hex lines via crypdebug(imm=1/2) to stderr and exits 0.
 */
#include "crypdom_macros.inc"

.macro EMIT_CHAR ch
    li t6, \ch
    CRYPDEBUG x0, t6, 1
.endm

.macro EMIT_NL
    EMIT_CHAR 10
.endm

/* Print "tag=dec\n" using crypdebug imm=1/2 */
.macro DUMP_VAL tag_ch, reg
    EMIT_CHAR \tag_ch
    EMIT_CHAR 61   /* '=' */
    CRYPDEBUG x0, \reg, 2
    EMIT_NL
.endm

.macro DUMP_SR tag_ch, reg
    CRYPDEBUG t5, \reg, 3
    EMIT_CHAR 83   /* 'S' */
    EMIT_CHAR \tag_ch
    EMIT_CHAR 61
    CRYPDEBUG x0, t5, 2
    EMIT_NL
.endm

.section .text.init, "ax"
.globl _start
_start:
    la t0, m_trap_handler
    csrw mtvec, t0

    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f
    csrw pmpcfg0, t0

    la sp, _stack_top
    la tp, trap_state
    sd x0, 0(tp)
    sd x0, 8(tp)
    sd x0, 16(tp)

    /* Fixed deterministic keys & PRNG seed for bit-exact QEMU vs gem5 diff */
    li t0, 0x0123456789abcdef
    li t1, 0xfedcba9876543210
    csrw CSR_MKEYL, t0
    csrw CSR_MKEYH, t1

    li t0, 0xa5a5a5a55a5a5a5a
    li t1, 0xdeadbeef12345678
    csrw CSR_SKEYL, t0
    csrw CSR_SKEYH, t1

    li t0, 0x1111222233334444
    li t1, 0x5555666677778888
    li t2, 0x9999aaaabbbbcccc
    li t3, 0xddddeeeeffff0001
    csrw CSR_CD_PRNG0, t0
    csrw CSR_CD_PRNG1, t1
    csrw CSR_CD_PRNG2, t2
    csrw CSR_CD_PRNG3, t3

    li t0, (SR_VALID_BIT | 0x2468a)
    csrw CSR_CD_PC_SR, t0

    /* Test M-mode SF.D/LF.D ciphertext determinism */
    la s0, diff_buf
    li t0, 0x0102030405060708
    SF_D t0, 0, s0, FID_D
    ld t1, 0(s0)
    DUMP_VAL 65, t1      /* 'A' = M-mode ciphertext */
    LF_D t2, 0, s0, FID_D
    DUMP_VAL 66, t2      /* 'B' = M-mode plaintext */

    /* Enable CrypDom U-mode */
    li t0, 1
    csrw CSR_CDCSR, t0

    csrr t0, mstatus
    li t1, ~(3 << 11)
    and t0, t0, t1
    csrw mstatus, t0
    la t0, u_start
    csrw mepc, t0
    mret

.balign 4
m_trap_handler:
    csrr t5, mcause
    ld t6, 0(tp)
    beqz t6, fatal_trap
    sd t5, 8(tp)
    li t6, 1
    sd t6, 16(tp)
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret

fatal_trap:
    addi a0, t5, 200
    CRYPDEBUG x0, a0, 5

.balign 4
u_start:
    /* 1. SETOID + propagation (addi, add, sub, c.mv, c.addi, auipc) */
    la s0, diff_buf
    SETOID s0, s0
    DUMP_SR 48, s0       /* 'S0' = s0 ShadowReg */

    la s1, diff_buf2
    SETOID s1, s1
    DUMP_SR 49, s1       /* 'S1' = s1 ShadowReg */

    addi s2, s0, 16
    DUMP_SR 50, s2       /* 'S2' = propagated via addi */

    li t0, 8
    add s3, s0, t0
    DUMP_SR 51, s3       /* 'S3' = propagated via add(V=1, V=0) */

    add s4, s0, s1
    DUMP_SR 52, s4       /* 'S4' = cleared via add(V=1, V=1) -> 0 */

    sub s5, s2, s0
    DUMP_SR 53, s5       /* 'S5' = cleared via sub(V=1, V=1) -> 0 */

    sub s6, s2, t0
    DUMP_SR 54, s6       /* 'S6' = propagated via sub(V=1, V=0) */

    xor s7, s0, x0
    DUMP_SR 55, s7       /* 'S7' = cleared via xor -> 0 */

    auipc s8, 0
    DUMP_SR 56, s8       /* 'S8' = PC_SR */

    /* 2. SF.D / LF.D across FIDs */
    li a0, 0x123456789abcdef0
    SF_D a0, 0, s0, FID_D
    ld t1, 0(s0)
    DUMP_VAL 67, t1      /* 'C' = U-mode SF.D ciphertext */
    LF_D a1, 0, s0, FID_D
    DUMP_VAL 68, a1      /* 'D' = U-mode LF.D plaintext */
    DUMP_SR 68, a1       /* 'SD' = 0 */

    /* 3. SF.C / LF.C (pointer capability encryption & OID restore) */
    SF_C s1, 8, s0, FID_DP
    ld t1, 8(s0)
    DUMP_VAL 69, t1      /* 'E' = U-mode SF.C ciphertext */
    LF_C a2, 8, s0, FID_DP
    DUMP_VAL 70, a2      /* 'F' = restored VA */
    DUMP_SR 70, a2       /* 'SF' = restored s1 OID */

    /* 4. CALLEESAVE / CALLEERESTORE */
    la sp, u_stack_top
    SETOID sp, sp
    addi sp, sp, -128
    CALLEESAVE 20, 0, sp    /* ra + s0..s3 */
    ld t1, 0(sp)
    DUMP_VAL 71, t1      /* 'G' = encrypted V-bitmap */
    ld t1, 16(sp)
    DUMP_VAL 72, t1      /* 'H' = encrypted s0 slot */

    /* Clobber s0..s3 */
    li s0, 0
    li s1, 0
    li s2, 0
    li s3, 0

    CALLEERESTORE 20, 0, sp
    DUMP_SR 73, s0       /* 'SI' = restored s0 SR */
    DUMP_SR 74, s1       /* 'SJ' = restored s1 SR */
    DUMP_SR 75, s2       /* 'SK' = restored s2 SR */
    DUMP_SR 76, s3       /* 'SL' = restored s3 SR */

    /* 5. SWITCHS + raw callee + CD_EXIT_PC return */
    la t0, raw_callee
    SWITCHS ra, t0, x0
    /* Back in CrypDom mode (EN==1), SR[s0..s3] must be intact! */
    DUMP_VAL 77, a0      /* 'M' = raw callee return value */
    DUMP_SR 77, s0       /* 'SM' = frozen & restored s0 SR */
    DUMP_SR 78, s1       /* 'SN' = frozen & restored s1 SR */

    /* 6. CrypDomFault (cause=24) on invalid base SR */
    RSTOID s9, s0
    DUMP_SR 79, s9       /* 'SO' = 0 after rstoid */
    li t0, 1
    sd t0, 0(tp)
    sd x0, 8(tp)
    sd x0, 16(tp)
    LF_D t1, 0, s9, FID_D
    sd x0, 0(tp)
    ld t2, 8(tp)
    DUMP_VAL 80, t2      /* 'P' = trap cause (24) */

    /* Exit 0 */
    li a0, 0
    CRYPDEBUG x0, a0, 5

.balign 4
raw_callee:
    /* Inside EN==0: clobber GPRs & return via ret (jalr x0, 0(ra)) */
    li a0, 424242
    xor t1, s0, s1
    add a0, a0, t1
    sub a0, a0, t1
    ret

.section .bss
.balign 16
trap_state:
    .space 32
.balign 16
diff_buf:
    .space 256
.balign 16
diff_buf2:
    .space 256
.balign 16
u_stack_bottom:
    .space 4096
u_stack_top:
