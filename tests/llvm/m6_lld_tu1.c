/* M6 LLD Cross-TU test — TU1: defines target object & TLS secret + its .crypdom_meta */
#include <stdint.h>

struct target_obj {
	uint64_t secret;
	uint64_t pad;
} __attribute__((aligned(8)));

__attribute__((aligned(8), used))
struct target_obj g_tu1_obj = { 0xCAFEBABE11223344ULL, 0x9988776655443322ULL };

__attribute__((aligned(8), used))
__thread uint64_t g_tu1_tls_secret = 0x13572468AABBCCDDULL;

/* Emit 32-byte .crypdom_meta entries with real ELF R_RISCV_64 relocations */
__asm__(
    ".section .crypdom_meta,\"\",@progbits\n"
    ".p2align 3\n"
    /* Record 1: g_tu1_obj.secret (owner=GlobalObject(g_tu1_obj), fid=0(F_D), form_r=0(SF.D)) */
    ".quad g_tu1_obj\n"      /* +0  field_addr */
    ".quad g_tu1_obj\n"      /* +8  owner_sym  */
    ".quad 0\n"              /* +16 target_sym */
    ".byte 0, 0, 1, 0\n"     /* +24 fid=0, form_r=0, owner_kind=1(GlobalObj), target_kind=0 */
    ".long 1\n"              /* +28 count=1 */
    /* Record 2: g_tu1_tls_secret (owner=TLS, fid=0(F_D), form_r=0(SF.D)) */
    ".quad g_tu1_tls_secret\n"
    ".quad 0\n"
    ".quad 0\n"
    ".byte 0, 0, 2, 0\n"     /* fid=0, form_r=0, owner_kind=2(TLS), target_kind=0 */
    ".long 1\n"
    ".previous\n"
);
