/* M6 LLD Cross-TU test — TU2: cross-TU global ptr, .rodata ptr table, fn ptr -> run LIVE on FreeBSD rtld-elf! */
#include <sys/types.h>
#include <sys/auxv.h>
#include <sys/crypdom.h>
#include <stdint.h>
#include <stdio.h>

struct target_obj {
	uint64_t secret;
	uint64_t pad;
} __attribute__((aligned(8)));

extern struct target_obj g_tu1_obj;
extern __thread uint64_t g_tu1_tls_secret;

static int tu2_helper(int x) { return x + 100; }

__attribute__((aligned(8), used))
struct target_obj *g_tu2_ptr = &g_tu1_obj;

__attribute__((aligned(8), used))
int (*g_tu2_fn)(int) = &tu2_helper;

__attribute__((section(".rodata.m6"), aligned(8), used))
struct target_obj * const g_tu2_ro[2] = { &g_tu1_obj, NULL };

/* Cross-TU .crypdom_meta referencing g_tu1_obj from TU1! */
__asm__(
    ".section .crypdom_meta,\"\",@progbits\n"
    ".p2align 3\n"
    /* Record 3: g_tu2_ptr (owner=PC/GOT, target=GlobalObject(g_tu1_obj), fid=2(F_DP), form_r=1(SF.C)) */
    ".quad g_tu2_ptr\n"
    ".quad 0\n"
    ".quad g_tu1_obj\n"
    ".byte 2, 1, 0, 1\n"     /* fid=2, form_r=1, owner_kind=0(PC/GOT), target_kind=1(GlobalObj) */
    ".long 1\n"
    /* Record 4: g_tu2_fn (owner=PC/GOT, target=PC, fid=1(F_CP), form_r=1(SF.C)) */
    ".quad g_tu2_fn\n"
    ".quad 0\n"
    ".quad 0\n"
    ".byte 1, 1, 0, 2\n"     /* fid=1, form_r=1, owner_kind=0(PC/GOT), target_kind=2(PC) */
    ".long 1\n"
    /* Record 5: g_tu2_ro[0..1] in .rodata (LLD auto-detects CRYPDOM_REC_RO!) */
    ".quad g_tu2_ro\n"
    ".quad 0\n"
    ".quad g_tu1_obj\n"
    ".byte 2, 1, 0, 1\n"
    ".long 2\n"
    ".previous\n"
);

static inline uintptr_t cd_pc_tag(const void *p) {
	uintptr_t a, b, c, d;
	__asm__ __volatile__(
	    "auipc %0, 0\n\t"
	    "rstoid %1, %0\n\t"
	    "sub %0, %0, %1\n\t"
	    "rstoid %2, %4\n\t"
	    "add %3, %0, %2\n\t"
	    : "=&r"(a), "=&r"(b), "=&r"(c), "=&r"(d) : "r"(p));
	return d;
}

static inline uintptr_t cd_tp_tag(const void *p) {
	uintptr_t a, b, c, d;
	__asm__ __volatile__(
	    "rstoid %1, tp\n\t"
	    "sub %0, tp, %1\n\t"
	    "rstoid %2, %4\n\t"
	    "add %3, %0, %2\n\t"
	    : "=&r"(a), "=&r"(b), "=&r"(c), "=&r"(d) : "r"(p));
	return d;
}

int main(void) {
	int fail = 0;
	printf("=== M6 LLD -> FreeBSD rtld-elf Native CrypDom Gate ===\n");

	/* 1. Verify LLD emitted PT_RISCV_CRYPDOM and kernel passed AT_CRYPDOM_HEADER */
	void *hdr_p = NULL;
	int rc = elf_aux_info(AT_CRYPDOM_HEADER, &hdr_p, sizeof(hdr_p));
	if (rc != 0 || hdr_p == NULL) {
		printf("[FAIL] AT_CRYPDOM_HEADER missing (rc=%d)\n", rc);
		return 1;
	}
	const crypdom_header_t *hdr = (const crypdom_header_t *)hdr_p;
	printf("[PASS] LLD synthesized .crypdom_header at %p (magic=0x%x id_count=%lu rec_count=%lu)\n",
	    hdr_p, hdr->magic, (unsigned long)hdr->id_count, (unsigned long)hdr->record_count);
	if (hdr->id_count != 1 || hdr->record_count != 5) {
		printf("[FAIL] Expected deduplicated id_count=1 and record_count=5!\n");
		fail++;
	}

	/* 2. Cross-TU global pointer g_tu2_ptr -> g_tu1_obj.secret (using native mnemonics!) */
	uintptr_t b = cd_pc_tag(&g_tu2_ptr);
	uintptr_t p;
	uint64_t sec;
	__asm__ __volatile__("lf.c %0, 0(%1), 2" : "=r"(p) : "r"(b) : "memory");
	__asm__ __volatile__("lf.d %0, 0(%1), 0" : "=r"(sec) : "r"(p) : "memory");
	if (sec == 0xCAFEBABE11223344ULL)
		printf("[PASS] Cross-TU g_tu2_ptr -> g_tu1_obj.secret == 0x%lx (dedup OID matched!)\n", (unsigned long)sec);
	else {
		printf("[FAIL] Cross-TU decrypt mismatch: 0x%lx\n", (unsigned long)sec);
		fail++;
	}

	/* 3. .rodata pointer table (LLD auto-detected CRYPDOM_REC_RO!) */
	uintptr_t rb0 = cd_pc_tag(&g_tu2_ro[0]);
	uintptr_t rp0;
	uint64_t rsec;
	__asm__ __volatile__("lf.c %0, 0(%1), 2" : "=r"(rp0) : "r"(rb0) : "memory");
	__asm__ __volatile__("lf.d %0, 0(%1), 0" : "=r"(rsec) : "r"(rp0) : "memory");
	uintptr_t rb1 = cd_pc_tag(&g_tu2_ro[1]);
	uintptr_t rp1;
	__asm__ __volatile__("lf.c %0, 0(%1), 2" : "=r"(rp1) : "r"(rb1) : "memory");
	if (rsec == 0xCAFEBABE11223344ULL && rp1 == 0)
		printf("[PASS] .rodata table auto-marked RO by LLD & decrypted cleanly!\n");
	else {
		printf("[FAIL] .rodata table mismatch (rsec=0x%lx rp1=0x%lx)\n", (unsigned long)rsec, (unsigned long)rp1);
		fail++;
	}

	/* 4. Function pointer */
	uintptr_t fb = cd_pc_tag(&g_tu2_fn);
	uintptr_t fptr;
	__asm__ __volatile__("lf.c %0, 0(%1), 1" : "=r"(fptr) : "r"(fb) : "memory");
	int fval = ((int (*)(int))fptr)(23);
	if (fval == 123)
		printf("[PASS] Function pointer decrypted & called -> %d\n", fval);
	else {
		printf("[FAIL] Function pointer returned %d\n", fval);
		fail++;
	}

	/* 5. Cross-TU TLS secret */
	uintptr_t tb = cd_tp_tag(&g_tu1_tls_secret);
	uint64_t tsec;
	__asm__ __volatile__("lf.d %0, 0(%1), 0" : "=r"(tsec) : "r"(tb) : "memory");
	if (tsec == 0x13572468AABBCCDDULL)
		printf("[PASS] Cross-TU TLS secret decrypted -> 0x%lx\n", (unsigned long)tsec);
	else {
		printf("[FAIL] TLS secret mismatch: 0x%lx\n", (unsigned long)tsec);
		fail++;
	}

	printf("=== M6 Summary: %s (failures=%d) ===\n", fail == 0 ? "ALL PASS" : "FAILED", fail);
	return fail ? 1 : 0;
}
