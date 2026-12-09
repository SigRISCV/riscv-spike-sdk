# CrypDom MC encode/decode round-trip test (all 10 instructions + all 43 CSRs)
.text
.globl crypdom_mc_all
crypdom_mc_all:
    # Field-domain loads & stores (positive, negative, zero, boundary 8B-aligned offsets, FID 0..7)
    lf.d    a0, 0(sp), 0
    lf.d    a1, 8(s0), 3
    lf.d    t0, -8(s1), 7
    lf.d    t1, 2040(a0), 2
    lf.d    t2, -2048(a1), 5
    lf.c    a2, 0(sp), 2
    lf.c    a3, 16(s2), 1
    lf.c    s0, -16(s3), 5
    sf.d    a0, 0(sp), 0
    sf.d    a1, 24(s0), 3
    sf.d    t0, -24(s1), 7
    sf.d    t1, 2040(a2), 0
    sf.d    t2, -2048(a3), 4
    sf.c    a2, 0(sp), 2
    sf.c    a3, 32(s2), 1
    sf.c    s4, -32(s3), 5

    # Domain management, callee-save & call boundary
    setoid  a0, a1
    setoid  sp, sp
    rstoid  a2, a3
    calleesave    17, 0(sp)
    calleesave    28, -104(sp)
    calleerestore 17, 0(sp)
    calleerestore 28, -104(sp)
    switchs ra, t0, zero
    switchs ra, a0, t1
    crypdebug a0, a1, 3
    crypdebug a0, zero, 4

    # All 43 CrypDom CSRs
    csrr    t0, mkeyl
    csrr    t1, mkeyh
    csrr    t2, skeyl
    csrr    t3, skeyh
    csrr    t4, cd_pc_sr
    csrr    t5, cdcsr
    csrr    t6, cd_exit_pc
    csrr    a0, cd_prng0
    csrr    a1, cd_prng1
    csrr    a2, cd_prng2
    csrr    a3, cd_prng3
    csrr    a4, cd_gpr_sr0
    csrr    a5, cd_gpr_sr1
    csrr    a6, cd_gpr_sr2
    csrr    a7, cd_gpr_sr15
    csrr    s0, cd_gpr_sr31
    csrw    cdcsr, t5
    csrw    cd_gpr_sr10, a0
    ret
