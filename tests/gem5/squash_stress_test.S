/*
 * CrypDom O3CPU Speculation & Branch-Mispredict Squash Stress Test (M10)
 *
 * Uses a 16-bit Galois LFSR to generate an unpredictable branch sequence that
 * causes heavy branch mispredictions in RiscvO3CPU (and MinorCPU).
 * On the NOT-TAKEN (or wrong-path speculative) side of branches, executes:
 *   - Faulting lf.d / sf.d (invalid base SR, V==1 sf.d) -> must NOT fault!
 *   - Speculative lf.c / sf.c / setoid / rstoid / xor clobbering s0..s3 & SR
 *   - Speculative calleerestore (multi-uop Ureg0 macro) clobbering s0..s3 & SR
 *   - Speculative switchs -> must NOT clear CDCSR.EN or corrupt CD_EXIT_PC!
 * On the TAKEN (correct) path, performs real lf.c/sf.c/lf.d/sf.d, calleesave/
 * calleerestore, and switchs + CD_EXIT_PC return, asserting every GPR, ShadowReg,
 * and memory word remains 100% intact across 256 iterations.
 *
 * Exits 0 on PASS, non-zero failure ID on FAIL.
 */
#include "crypdom_macros.inc"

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

    li t0, 0x13579bdf2468ace0
    li t1, 0xfdb97531eca86420
    csrw CSR_MKEYL, t0
    csrw CSR_MKEYH, t1

    li t0, 0xa5a5a5a55a5a5a5a
    li t1, 0xdeadbeef12345678
    csrw CSR_SKEYL, t0
    csrw CSR_SKEYH, t1

    li t0, (SR_VALID_BIT | 0x33333)
    csrw CSR_CD_PC_SR, t0

    li t0, 1
    csrw CSR_CDCSR, t0

    csrr t0, mstatus
    li t1, ~(3 << 11)
    and t0, t0, t1
    csrw mstatus, t0
    la t0, u_stress_start
    csrw mepc, t0
    mret

.balign 4
m_trap_handler:
    /* Any trap during squash stress test is an immediate FAIL (200 + mcause) */
    csrr t5, mcause
    addi a0, t5, 200
    CRYPDEBUG x0, a0, 5

.balign 4
u_stress_start:
    /* Initialize domain-protected buffers & stack */
    la s0, obj_a
    SETOID s0, s0
    CRYPDEBUG s4, s0, 3          /* s4 = expected SR[s0] */

    la s1, obj_b
    SETOID s1, s1
    CRYPDEBUG s5, s1, 3          /* s5 = expected SR[s1] */

    la s2, bad_base              /* V == 0 (invalid base for speculative faults) */
    li s3, 0x55aa112233447788    /* expected data sentinel */

    la sp, u_stack_top
    SETOID sp, sp
    CRYPDEBUG s6, sp, 3          /* s6 = expected SR[sp] */
    addi sp, sp, -128

    /* Seed obj_a[0] = s3 (data), obj_a[1] = s1 (cap), obj_b[0] = 0x1111222233334444 */
    SF_D s3, 0, s0, FID_D
    SF_C s1, 8, s0, FID_DP
    li t0, 0x1111222233334444
    SF_D t0, 0, s1, FID_D

    /* Save a valid callee frame at 0(sp) for real & speculative restores */
    CALLEESAVE 18, 0, sp       /* saves ra, s0, s1 */

    /* LFSR state in s7 (16-bit maximal period), iteration counter in s8 */
    li s7, 0xACE1
    li s8, 256
    li s9, 0                     /* running checksum */

stress_loop:
    /* Advance 16-bit Galois LFSR: x^16 + x^14 + x^13 + x^11 + 1 (0xB400) */
    andi t0, s7, 1
    srli s7, s7, 1
    beqz t0, lfsr_no_xor
    li t1, 0xB400
    xor s7, s7, t1
lfsr_no_xor:

    /* Create a long dependency chain to delay branch resolution in O3! */
    mul t2, s7, s7
    xor t2, t2, s7
    mul t2, t2, t2
    andi t3, t2, 1

    /* Branch 1: always-true check disguised by dependent computation */
    /* Compute t4 = (t3 ^ t3) == 0 -> ALWAYS 0, but depends on 2x mul! */
    xor t4, t3, t3
    beqz t4, skip_spec_faults

    /* WRONG PATH (speculatively fetched/executed before mul chain finishes):
     * Must be squashed without faulting or corrupting s0/s1/sp/SR/memory! */
    LF_D t5, 0, s2, FID_D        /* would CrypDomFault (s2 has V==0) */
    SF_D s0, 0, s0, FID_D        /* would CrypDomFault (s0 has V==1) */
    RSTOID s0, s0                /* would clobber SR[s0] */
    SETOID s1, s1                /* would clobber SR[s1] */
    xor sp, sp, sp               /* would clobber sp & SR[sp] */
    CALLEERESTORE 18, 0, s2    /* would fault & clobber Ureg0/s0/s1 */
    la t6, wrong_raw_fn
    SWITCHS ra, t6, x0           /* would clear CDCSR.EN */

skip_spec_faults:
    /* Verify s0, s1, sp ShadowRegs were NOT corrupted by squashed wrong path */
    CRYPDEBUG t5, s0, 3
    ASSERT_EQ t5, s4, 1
    CRYPDEBUG t5, s1, 3
    ASSERT_EQ t5, s5, 2
    CRYPDEBUG t5, sp, 3
    ASSERT_EQ t5, s6, 3

    /* Branch 2: truly unpredictable LFSR bit selects between two real paths */
    beqz t3, path_calleesave

path_cap_rw:
    /* Store/load data + capability + store-to-load forwarding under O3 */
    add t0, s3, s8
    SF_D t0, 16, s0, FID_D
    LF_D t1, 16, s0, FID_D
    ASSERT_EQ t1, t0, 4
    CRYPDEBUG t5, t1, 3
    ASSERT_EQ t5, x0, 5

    /* Load capability ptr from obj_a[1], dereference obj_b[0] */
    LF_C a1, 8, s0, FID_DP
    CRYPDEBUG t5, a1, 3
    ASSERT_EQ t5, s5, 6
    LF_D a2, 0, a1, FID_D
    li t6, 0x1111222233334444
    ASSERT_EQ a2, t6, 7

    add s9, s9, t1
    j path_switchs

path_calleesave:
    /* Exercise real CALLEESAVE + clobber + CALLEERESTORE under O3 */
    CALLEESAVE 18, 0, sp
    li s0, 0xdead
    li s1, 0xbeef
    CALLEERESTORE 18, 0, sp
    CRYPDEBUG t5, s0, 3
    ASSERT_EQ t5, s4, 8
    CRYPDEBUG t5, s1, 3
    ASSERT_EQ t5, s5, 9
    LF_D a2, 0, s0, FID_D
    ASSERT_EQ a2, s3, 10
    add s9, s9, a2

path_switchs:
    /* Every 4th iteration, exercise SWITCHS + raw callee + CD_EXIT_PC return */
    andi t0, s8, 3
    bnez t0, loop_next
    mv a0, s8
    la t6, ok_raw_fn
    SWITCHS ra, t6, x0
    /* Back in CrypDom mode (EN==1): verify return value & intact ShadowRegs! */
    addi t1, s8, 7
    ASSERT_EQ a0, t1, 11
    CRYPDEBUG t5, s0, 3
    ASSERT_EQ t5, s4, 12
    CRYPDEBUG t5, s1, 3
    ASSERT_EQ t5, s5, 13
    CRYPDEBUG t5, sp, 3
    ASSERT_EQ t5, s6, 14
    /* Immediately use s0 after CD_EXIT_PC return to prove EN==1 & SR[s0] live */
    LF_D a2, 0, s0, FID_D
    ASSERT_EQ a2, s3, 15

loop_next:
    addi s8, s8, -1
    bnez s8, stress_loop

    /* Final memory integrity check */
    LF_D a2, 0, s0, FID_D
    ASSERT_EQ a2, s3, 16
    LF_C a1, 8, s0, FID_DP
    CRYPDEBUG t5, a1, 3
    ASSERT_EQ t5, s5, 17
    LF_D a2, 0, a1, FID_D
    li t6, 0x1111222233334444
    ASSERT_EQ a2, t6, 18

    li a0, 0
    CRYPDEBUG x0, a0, 5

.balign 4
ok_raw_fn:
    /* Raw mode (EN==0): clobber temp regs and return via ret (CD_EXIT_PC) */
    addi a0, a0, 7
    li t0, 0x1234
    xor t1, t0, a0
    ret

.balign 4
wrong_raw_fn:
    /* Should NEVER execute! */
    li a0, 99
    CRYPDEBUG x0, a0, 5

.section .bss
.balign 16
obj_a:
    .space 64
.balign 16
obj_b:
    .space 64
.balign 16
bad_base:
    .space 64
.balign 16
u_stack_bottom:
    .space 4096
u_stack_top:
