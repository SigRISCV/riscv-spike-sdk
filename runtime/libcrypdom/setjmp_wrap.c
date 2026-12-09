/*
 * CrypDom-native setjmp/longjmp/sigsetjmp/siglongjmp runtime wrappers.
 *
 * Raw libc setjmp/longjmp cannot work across CrypDom switchs because:
 *  1. siglongjmp jumps directly to the sigsetjmp return PC, bypassing the
 *     siglongjmp call site CD_EXIT_PC and leaving CDCSR.EN == 0.
 *  2. Raw libc does not save/restore ShadowReg[s0..s11] or ShadowReg[sp].
 *
 * Here we run in CrypDom mode (CDCSR.EN == 1) and use CrypDom calleesave /
 * calleerestore + sf.c/lf.c sp so the entire jmp_buf is encrypted under the
 * jmp_buf object OID and preserves 100% of callee-saved ShadowRegs and sp.
 *
 * Layout inside FreeBSD riscv64 jmp_buf / sigjmp_buf (512 bytes, 16B aligned):
 *   0x00 .. 0x68 : calleesave 0x1c (vmap, ra, s0..s11 + all ShadowRegs)
 *   0x70         : sp (sf.c / lf.c, fid=0)
 *   0x78 .. 0xd0 : fs0 .. fs11 (12 x 8 bytes)
 *   0xd8         : savemask flag (long, 0 or non-zero)
 *   0xe0 .. 0xef : sigset_t (16 bytes on FreeBSD)
 */
#include <signal.h>
#include <stddef.h>

void __crypdom_sigmask_op(int save, void *mask_ptr) {
    sigset_t *ss = (sigset_t *)mask_ptr;
    if (save) {
        sigprocmask(SIG_SETMASK, NULL, ss);
    } else {
        sigprocmask(SIG_SETMASK, ss, NULL);
    }
}

__attribute__((naked)) int __crypdom__setjmp(void *env __attribute__((unused))) {
    __asm__ volatile(
        "calleesave 0x1c, 0x0(a0)\n"
        "sf.c sp, 0x70(a0), 0\n"
        "fsd fs0,  0x78(a0)\n"
        "fsd fs1,  0x80(a0)\n"
        "fsd fs2,  0x88(a0)\n"
        "fsd fs3,  0x90(a0)\n"
        "fsd fs4,  0x98(a0)\n"
        "fsd fs5,  0xa0(a0)\n"
        "fsd fs6,  0xa8(a0)\n"
        "fsd fs7,  0xb0(a0)\n"
        "fsd fs8,  0xb8(a0)\n"
        "fsd fs9,  0xc0(a0)\n"
        "fsd fs10, 0xc8(a0)\n"
        "fsd fs11, 0xd0(a0)\n"
        "sd zero,  0xd8(a0)\n"
        "li a0, 0\n"
        "ret\n"
    );
}

__attribute__((naked)) void __crypdom__longjmp(void *env __attribute__((unused)), int val __attribute__((unused))) {
    __asm__ volatile(
        "fld fs0,  0x78(a0)\n"
        "fld fs1,  0x80(a0)\n"
        "fld fs2,  0x88(a0)\n"
        "fld fs3,  0x90(a0)\n"
        "fld fs4,  0x98(a0)\n"
        "fld fs5,  0xa0(a0)\n"
        "fld fs6,  0xa8(a0)\n"
        "fld fs7,  0xb0(a0)\n"
        "fld fs8,  0xb8(a0)\n"
        "fld fs9,  0xc0(a0)\n"
        "fld fs10, 0xc8(a0)\n"
        "fld fs11, 0xd0(a0)\n"
        "lf.c sp, 0x70(a0), 0\n"
        "calleerestore 0x1c, 0x0(a0)\n"
        "seqz t0, a1\n"
        "add a0, a1, t0\n"
        "ret\n"
    );
}

__attribute__((naked)) int __crypdom_sigsetjmp(void *env __attribute__((unused)), int savemask __attribute__((unused))) {
    __asm__ volatile(
        "calleesave 0x1c, 0x0(a0)\n"
        "sf.c sp, 0x70(a0), 0\n"
        "fsd fs0,  0x78(a0)\n"
        "fsd fs1,  0x80(a0)\n"
        "fsd fs2,  0x88(a0)\n"
        "fsd fs3,  0x90(a0)\n"
        "fsd fs4,  0x98(a0)\n"
        "fsd fs5,  0xa0(a0)\n"
        "fsd fs6,  0xa8(a0)\n"
        "fsd fs7,  0xb0(a0)\n"
        "fsd fs8,  0xb8(a0)\n"
        "fsd fs9,  0xc0(a0)\n"
        "fsd fs10, 0xc8(a0)\n"
        "fsd fs11, 0xd0(a0)\n"
        "sd a1,    0xd8(a0)\n"
        "beqz a1, 1f\n"
        "mv s0, a0\n"
        "addi a1, a0, 0xe0\n"
        "li a0, 1\n"
        "call __crypdom_sigmask_op\n"
        "mv a0, s0\n"
        "calleerestore 0x1c, 0x0(a0)\n"
        "1:\n"
        "li a0, 0\n"
        "ret\n"
    );
}

__attribute__((naked)) void __crypdom_siglongjmp(void *env __attribute__((unused)), int val __attribute__((unused))) {
    __asm__ volatile(
        "ld t0, 0xd8(a0)\n"
        "beqz t0, 1f\n"
        "mv s0, a0\n"
        "mv s1, a1\n"
        "addi a1, a0, 0xe0\n"
        "li a0, 0\n"
        "call __crypdom_sigmask_op\n"
        "mv a0, s0\n"
        "mv a1, s1\n"
        "1:\n"
        "tail __crypdom__longjmp\n"
    );
}

__attribute__((naked)) int __crypdom_setjmp(void *env __attribute__((unused))) {
    __asm__ volatile(
        "li a1, 1\n"
        "tail __crypdom_sigsetjmp\n"
    );
}

__attribute__((naked)) void __crypdom_longjmp(void *env __attribute__((unused)), int val __attribute__((unused))) {
    __asm__ volatile(
        "tail __crypdom_siglongjmp\n"
    );
}
