/*
 * Comprehensive CrypDom Baremetal ISA Test Suite (M2 Core + M3 Boundary & Red-Team)
 * Runs on QEMU (-M virt -bios none -cpu rv64,xcrypdom=true) and later gem5.
 * Exits 0 on 100% PASS, or non-zero test ID (1..255) on first failure.
 */
#include "crypdom_macros.inc"

.section .text.init, "ax"
.globl _start
_start:
    /* Set up M-mode trap handler & PMP (allow all R/W/X in U-mode) */
    la t0, m_trap_handler
    csrw mtvec, t0

    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f          /* NAPOT | R | W | X */
    csrw pmpcfg0, t0

    /* Set up stack & trap_state pointer in tp */
    la sp, _stack_top
    la tp, trap_state
    sd x0, 0(tp)
    sd x0, 8(tp)
    sd x0, 16(tp)

    /* ================================================================
     * TEST 1..3: M-mode CSRs & M-mode MKEY LF.D / SF.D wrapping
     * ================================================================ */
    li t0, 0x0123456789abcdef
    li t1, 0xfedcba9876543210
    csrw CSR_MKEYL, t0
    csrw CSR_MKEYH, t1
    csrr t2, CSR_MKEYL
    csrr t3, CSR_MKEYH
    ASSERT_EQ t0, t2, 1
    ASSERT_EQ t1, t3, 2

    /* M-mode SF.D / LF.D uses MKEY (oid=0, bypasses V check) */
    la s0, test_buf
    li t0, 0x1122334455667788
    SF_D t0, 0, s0, FID_D
    ld t1, 0(s0)
    ASSERT_NE t0, t1, 3          /* ciphertext != plaintext */
    LF_D t2, 0, s0, FID_D
    ASSERT_EQ t0, t2, 4          /* exact M-mode decryption */

    /* Configure S-mode/process CrypDom state before dropping to U-mode */
    li t0, 0xa5a5a5a55a5a5a5a
    li t1, 0xdeadbeef12345678
    csrw CSR_SKEYL, t0
    csrw CSR_SKEYH, t1
    csrr t2, CSR_SKEYL
    csrr t3, CSR_SKEYH
    ASSERT_EQ t0, t2, 5
    ASSERT_EQ t1, t3, 6

    /* Verify CD_GPR_SR0 is hardwired zero; CD_PC_SR stores (V=1, OID=0x12345) */
    li t0, 0x03ffffff
    csrw CSR_CD_GPR_SR0, t0
    csrr t1, CSR_CD_GPR_SR0
    ASSERT_EQ t1, x0, 7

    li t0, (SR_VALID_BIT | 0x12345)
    csrw CSR_CD_PC_SR, t0
    csrr t1, CSR_CD_PC_SR
    ASSERT_EQ t0, t1, 8

    /* Enable CrypDom U-mode (CDCSR.EN = 1) */
    li t0, 1
    csrw CSR_CDCSR, t0
    csrr t1, CSR_CDCSR
    andi t1, t1, 1
    ASSERT_EQ t0, t1, 9

    /* Drop from M-mode to U-mode at u_mode_entry */
    csrr t0, mstatus
    li t1, ~(3 << 11)    /* MPP = 0 (U-mode) */
    and t0, t0, t1
    csrw mstatus, t0
    la t0, u_mode_entry
    csrw mepc, t0
    mret

/* ================================================================
 * M-mode Trap Handler
 * ================================================================ */
.balign 4
m_trap_handler:
    csrr t5, mcause
    /* Check if trap was expected */
    ld t6, 0(tp)
    beqz t6, unexpected_trap
    sd t5, 8(tp)
    li t6, 1
    sd t6, 16(tp)
    /* Advance mepc past the faulting 4-byte instruction */
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret

unexpected_trap:
    /* Exit with 200 + mcause for easy diagnosis */
    addi a0, t5, 200
    CRYPDEBUG x0, a0, 5

/* ================================================================
 * U-mode Test Suite (CDCSR.EN == 1)
 * ================================================================ */
.balign 4
u_mode_entry:

    /* TEST 10: U-mode access to privileged CrypDom CSRs must trap (Illegal Inst) */
    EXPECT_TRAP CAUSE_ILLEGAL_INST, 10
    csrr t0, CSR_SKEYL
    CHECK_TRAP_HIT CAUSE_ILLEGAL_INST, 10

    EXPECT_TRAP CAUSE_ILLEGAL_INST, 11
    csrr t0, CSR_CD_GPR_SR1
    CHECK_TRAP_HIT CAUSE_ILLEGAL_INST, 11

    EXPECT_TRAP CAUSE_ILLEGAL_INST, 12
    csrr t0, CSR_CDCSR
    CHECK_TRAP_HIT CAUSE_ILLEGAL_INST, 12

    /* TEST 13..16: SETOID & RSTOID semantics, non-zero unique random OIDs, x0 invariant */
    la t0, test_buf
    SETOID s0, t0
    ASSERT_EQ s0, t0, 13
    GET_SR t1, s0
    li t2, SR_VALID_BIT
    and t3, t1, t2
    ASSERT_EQ t3, t2, 14         /* V == 1 */
    li t2, SR_OID_MASK
    and t3, t1, t2
    ASSERT_NE t3, x0, 15         /* OID != 0 */

    SETOID s1, t0
    GET_SR t2, s1
    ASSERT_NE t1, t2, 16         /* Fresh random OID distinct from s0 */

    SETOID x0, t0
    GET_SR t3, x0
    ASSERT_EQ t3, x0, 17         /* x0 ShadowReg stays 0 */

    RSTOID t4, s0
    ASSERT_EQ t4, s0, 18
    GET_SR t3, t4
    ASSERT_EQ t3, x0, 19         /* RSTOID clears V & OID */

    /* TEST 20..28: ShadowReg propagation & clearing (RVI + RVC) */
    /* ADDI / MV propagates */
    addi t0, s0, 16
    GET_SR t1, s0
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 20

    /* Same-register ADDI (rd == rs1) propagates */
    mv t0, s0
    addi t0, t0, 8
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 21

    /* C.LI / ADDI from x0 clears */
    mv t0, s0
    li t0, 42
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 22

    /* ADD ptr + int & int + ptr propagate */
    li t3, 24
    add t0, s0, t3
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 23

    add t0, t3, s0
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 24

    /* ADD ptr + ptr CLEARS SR */
    add t0, s0, s1
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 25

    /* SUB ptr - int propagates; ptr - ptr and int - ptr CLEAR SR */
    sub t0, s0, t3
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 26

    sub t0, s0, s1
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 27

    sub t0, t3, s0
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 28

    /* Non-pointer ops (XOR, AND, OR, MUL, SLLI, LD, LUI, ADDIW) clear SR */
    mv t0, s0
    xor t0, s0, x0
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 29

    or t0, s0, x0
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 30

    li t3, 1
    mul t0, s0, t3
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 31

    slli t0, s0, 0
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 32

    addiw t0, s0, 0
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 33

    ld t0, 0(s0)
    GET_SR t2, t0
    ASSERT_EQ t2, x0, 34

    /* AUIPC & JAL propagate PC_SR */
    GET_PC_SR t4
    auipc t0, 0
    GET_SR t2, t0
    ASSERT_EQ t2, t4, 35

    jal t0, 1f
1:
    GET_SR t2, t0
    ASSERT_EQ t2, t4, 36

    /* Out-of-bounds arithmetic carrying past bit 39 cannot alter ShadowReg OID */
    li t3, 1
    slli t3, t3, 45
    add t0, s0, t3
    GET_SR t2, t0
    ASSERT_EQ t1, t2, 37

    /* TEST 38..42: SF.D / LF.D across offsets (0, +8, +2040, -8) & FIDs (0..7) */
    li t0, 0x0102030405060708
    SF_D t0, 0, s0, FID_D
    ld t1, 0(s0)
    ASSERT_NE t0, t1, 38         /* Stored as ciphertext */
    LF_D t2, 0, s0, FID_D
    ASSERT_EQ t0, t2, 39
    GET_SR t3, t2
    ASSERT_EQ t3, x0, 40         /* LF.D clears destination SR */

    /* Positive +2040 and negative -8 scaled offsets */
    addi s2, s0, 2040
    addi s2, s2, 8
    li t0, 0xabcdef0123456789
    SF_D t0, -8, s2, 7
    LF_D t2, 2040, s0, 7
    ASSERT_EQ t0, t2, 41

    /* TEST 42..46: SF.C / LF.C DomPtr round-trip + Canonical NULL + rtld oid_pool token */
    la t0, test_buf2
    SETOID s3, t0
    GET_SR s4, s3                /* Expected SR of s3 */
    SF_C s3, 16, s0, FID_DP
    LF_C t1, 16, s0, FID_DP
    ASSERT_EQ t1, s3, 42
    GET_SR t2, t1
    ASSERT_EQ t2, s4, 43         /* Exact (V=1, OID) recovered! */

    /* Canonical NULL (GPR=0, SR=0) via SF.C / LF.C */
    SF_C x0, 24, s0, FID_DP
    LF_C t1, 24, s0, FID_DP
    ASSERT_EQ t1, x0, 44
    GET_SR t2, t1
    ASSERT_EQ t2, x0, 45         /* Reloaded NULL has V=0, OID=0 */

    /* Dereferencing reloaded NULL or NULL+8 must raise CAUSE_CRYPDOM_FAULT */
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 46
    LF_D t3, 0, t1, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 46

    addi t1, t1, 8
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 47
    LF_D t3, 0, t1, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 47

    /* rtld oid_pool token: SETOID(0) -> GPR=0, V=1, OID!=0 survives SF.C/LF.C */
    SETOID t0, x0
    GET_SR t1, t0
    ASSERT_EQ t0, x0, 48
    ASSERT_NE t1, x0, 49
    SF_C t0, 32, s0, FID_DP
    LF_C t2, 32, s0, FID_DP
    ASSERT_EQ t2, x0, 50
    GET_SR t3, t2
    ASSERT_EQ t3, t1, 51         /* Token OID preserved! */

    /* TEST 52..56: Cryptographic Two-Level Ownership Isolation */
    /* 1) Object-Sensitive (OID mismatch: s0 vs s1 at exact same address) */
    li t0, 0x55aa55aa55aa55aa
    SF_D t0, 40, s0, FID_D
    fence rw, rw
    LF_D t1, 40, s1, FID_D
    ASSERT_NE t0, t1, 52

    /* 2) Field-Sensitive (FID mismatch: Listing 1 peers[F_DP] vs on_recv[F_CP]) */
    SF_C s3, 48, s0, FID_DP
    fence rw, rw
    LF_C t1, 48, s0, FID_CP
    ASSERT_NE t1, s3, 53

    /* 3) Form separation (r=0 SF.D vs r=1 LF.C, and SF.C vs LF.D) */
    li t0, 0x0000000080001000
    SF_D t0, 56, s0, FID_DP
    fence rw, rw
    LF_C t1, 56, s0, FID_DP
    ASSERT_NE t1, t0, 54

    SF_C s3, 64, s0, FID_DP
    fence rw, rw
    LF_D t1, 64, s0, FID_DP
    ASSERT_NE t1, s3, 55

    /* 4) Address binding (copy ciphertext from +40 to +72, decrypt at +72) */
    ld t1, 40(s0)
    sd t1, 72(s0)
    fence rw, rw
    LF_D t2, 72, s0, FID_D
    li t0, 0x55aa55aa55aa55aa
    ASSERT_NE t2, t0, 56

    /* 5) Plaintext overwrite via SD cannot forge valid ciphertext */
    sd t0, 80(s0)
    fence rw, rw
    LF_D t2, 80, s0, FID_D
    ASSERT_NE t2, t0, 57

    /* TEST 58..63: Strict V-bit checks & Strict 8-byte alignment checks */
    la t0, test_buf
    RSTOID t0, t0                /* Downgrade to raw base (V=0) */
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 58
    LF_D t1, 0, t0, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 58

    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 59
    SF_D t1, 0, t0, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 59

    /* SF.D with DomPtr source (V=1) -> fault 24 */
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 60
    SF_D s3, 88, s0, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 60

    /* SF.C with non-null raw integer (V=0, val!=0) -> fault 24 */
    li t0, 0x80001000
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 61
    SF_C t0, 88, s0, FID_DP
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 61

    /* Unaligned LF.D / SF.C -> CAUSE_MISALIGNED_LOAD (4) / STORE (6) */
    addi t0, s0, 4
    EXPECT_TRAP CAUSE_MISALIGNED_LOAD, 62
    LF_D t1, 0, t0, FID_D
    CHECK_TRAP_HIT CAUSE_MISALIGNED_LOAD, 62

    addi t0, s0, 2
    EXPECT_TRAP CAUSE_MISALIGNED_STORE, 63
    SF_C s3, 0, t0, FID_DP
    CHECK_TRAP_HIT CAUSE_MISALIGNED_STORE, 63

    /* ================================================================
     * M3 TESTS 70..89: CALLEESAVE / CALLEERESTORE (51-bit auth) & SWITCHS
     * ================================================================ */
    /* Create a dedicated stack frame DomPtr in s5 */
    la t0, callee_frame
    SETOID s5, t0

    /* Populate ra + s0..s3 with mixed DomPtrs, full 64-bit data, and NULL */
    la t0, test_buf
    SETOID s0, t0                /* s0 = DomPtr */
    li s1, 0xdeadbeefcafebabe    /* s1 = full 64-bit ordinary data (V=0) */
    li s2, 0                     /* s2 = canonical NULL (V=0) */
    la t0, test_buf2
    SETOID s3, t0                /* s3 = DomPtr */
    jal ra, 1f                   /* ra = PC DomPtr */
1:
    /* Save expected values and ShadowRegs in t0..t4 / temp_save area */
    la a7, expected_vals
    sd ra, 0(a7)
    sd s0, 8(a7)
    sd s1, 16(a7)
    sd s2, 24(a7)
    sd s3, 32(a7)
    GET_SR t0, ra; sd t0, 40(a7)
    GET_SR t0, s0; sd t0, 48(a7)
    GET_SR t0, s1; sd t0, 56(a7)
    GET_SR t0, s2; sd t0, 64(a7)
    GET_SR t0, s3; sd t0, 72(a7)

    /* seq = (1<<4) | 4 = 20 (ra + s0..s3) */
    CALLEESAVE 20, 0, s5

    /* Clobber all saved registers with opposite types! */
    li ra, 0x1111
    li s0, 0x2222
    SETOID s1, s5
    SETOID s2, s5
    li s3, 0x3333

    /* Restore via CALLEERESTORE */
    CALLEERESTORE 20, 0, s5

    /* Verify exact GPRs and ShadowRegs restored */
    ld t0, 0(a7);  ASSERT_EQ ra, t0, 70
    ld t0, 8(a7);  ASSERT_EQ s0, t0, 71
    ld t0, 16(a7); ASSERT_EQ s1, t0, 72
    ld t0, 24(a7); ASSERT_EQ s2, t0, 73
    ld t0, 32(a7); ASSERT_EQ s3, t0, 74
    GET_SR t1, ra; ld t0, 40(a7); ASSERT_EQ t1, t0, 75
    GET_SR t1, s0; ld t0, 48(a7); ASSERT_EQ t1, t0, 76
    GET_SR t1, s1; ld t0, 56(a7); ASSERT_EQ t1, t0, 77
    GET_SR t1, s2; ld t0, 64(a7); ASSERT_EQ t1, t0, 78
    GET_SR t1, s3; ld t0, 72(a7); ASSERT_EQ t1, t0, 79

    /* TEST 80: CALLEERESTORE when rs1 == s0 (self-restore atomicity!) */
    mv s4, s0
    GET_SR a6, s0
    mv s0, s5                    /* Use s0 as base frame pointer */
    CALLEESAVE 17, 0, s0         /* seq=17: ra + s0 */
    mv t0, s0
    CALLEERESTORE 17, 0, s0      /* Restores s0 itself! */
    ASSERT_EQ s0, t0, 80
    mv s0, s4                    /* Restore s0 for next tests */

    /* TEST 81: Red-team V-bitmap tampering -> 51-bit check triggers CAUSE_CRYPDOM_FAULT */
    CALLEESAVE 20, 0, s5
    ld t0, 0(s5)
    xori t0, t0, 1               /* Flip 1 bit of encrypted V-bitmap */
    sd t0, 0(s5)
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 81
    CALLEERESTORE 20, 0, s5
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 81

    /* TEST 82: Red-team wrong base OID on CALLEERESTORE -> CAUSE_CRYPDOM_FAULT */
    CALLEESAVE 20, 0, s5
    la t0, callee_frame
    SETOID s6, t0                /* Different OID, same address */
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 82
    CALLEERESTORE 20, 0, s6
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 82

    /* TEST 83: Invalid CALLEESAVE seq (seq=0, seq=13) -> Illegal Inst */
    EXPECT_TRAP CAUSE_ILLEGAL_INST, 83
    CALLEESAVE 0, 0, s5
    CHECK_TRAP_HIT CAUSE_ILLEGAL_INST, 83

    EXPECT_TRAP CAUSE_ILLEGAL_INST, 84
    CALLEESAVE 13, 0, s5
    CHECK_TRAP_HIT CAUSE_ILLEGAL_INST, 84

    /* TEST 85..89: 1-Cycle SWITCHS + Frozen ShadowRegs + __raw Callback + Tail Call */
    /* Prepare encrypted value under s0 before calling external __raw function */
    la t0, test_buf
    SETOID s0, t0
    GET_SR s7, s0                /* Expected frozen SR of s0 */
    li t0, 0xfeedface12345678
    SF_D t0, 128, s0, FID_D

    /* Call external __raw function (which also invokes a nested __raw callback!) */
    la t1, ext_raw_func
    SWITCHS ra, t1, x0

    /* Back in CrypDom mode: EN must be 1 again and s0's SR must be intact! */
    GET_SR t2, s0
    ASSERT_EQ t2, s7, 85
    LF_D t3, 128, s0, FID_D
    li t0, 0xfeedface12345678
    ASSERT_EQ t3, t0, 86         /* Decryption succeeds -> EN==1 and SR[s0] intact! */

    /* TEST 87: Tail-call SWITCHS (rs2 = ra, rd = x0) */
    jal ra, tail_caller
    /* Verify EN==1 after tail-call external return */
    LF_D t3, 128, s0, FID_D
    li t0, 0xfeedface12345678
    ASSERT_EQ t3, t0, 87

    /* ALL TESTS PASSED! Exit 0 */
    EXIT_CODE 0

/* Helper: invokes ext_raw_tail via tail-call SWITCHS */
.balign 4
tail_caller:
    la t1, ext_raw_tail
    SWITCHS x0, t1, ra

/* Simulated uninstrumented external library function (runs with CDCSR.EN == 0) */
.balign 4
ext_raw_func:
    addi sp, sp, -32
    sd ra, 24(sp)
    sd s0, 16(sp)

    /* Verify CrypDom instructions fault while CDCSR.EN == 0 */
    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 88
    SETOID t0, sp
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 88

    EXPECT_TRAP CAUSE_CRYPDOM_FAULT, 89
    LF_D t0, 0, s0, FID_D
    CHECK_TRAP_HIT CAUSE_CRYPDOM_FAULT, 89

    /* Clobber s0 with raw integer & call a __raw callback */
    li s0, 0x9999888877776666
    xor s0, s0, sp
    la t0, raw_callback_fn
    jalr ra, 0(t0)

    /* Restore caller's s0 GPR (SR[s0] stayed frozen in hardware!) and return */
    ld s0, 16(sp)
    ld ra, 24(sp)
    addi sp, sp, 32
    ret

/* Simulated __raw callback function (no CrypDom insns, safe in EN == 0) */
.balign 4
raw_callback_fn:
    li a0, 123
    mul a0, a0, a0
    ret

.balign 4
ext_raw_tail:
    li a0, 777
    ret

.section .bss
.balign 4096
trap_state:
    .space 64
.balign 4096
expected_vals:
    .space 128
.balign 4096
callee_frame:
    .space 256
.balign 4096
test_buf:
    .space 4096
.balign 4096
test_buf2:
    .space 4096
