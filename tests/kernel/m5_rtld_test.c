/*
 * M5 Gate Test Suite: FreeBSD rtld-elf Two-Level Domain Loader + auxv + cdefs
 */

#include <sys/types.h>
#include <sys/auxv.h>
#include <sys/crypdom.h>
#include <sys/wait.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Verify <sys/cdefs.h> defines __raw and __rand cleanly under stock Clang */
static int * __raw g_cdefs_raw_check = NULL;
static __rand uint64_t g_cdefs_rand_check = 0x1234ULL;

struct target_obj {
	uint64_t secret;
	uint64_t pad;
} __attribute__((aligned(8)));

struct mid_obj {
	struct target_obj *next;
	uint64_t tag;
} __attribute__((aligned(8)));

static int helper_fn(int x) {
	return x * 2;
}

/* Global objects initialized with plaintext values; rtld-elf encrypts them at load time */
__attribute__((aligned(8), used))
struct target_obj g_target_obj = { 0xDEADBEEFCAFE1234ULL, 0x1111222233334444ULL };

__attribute__((aligned(8), used))
struct mid_obj g_mid_obj = { &g_target_obj, 0x5566778899AABBCCULL };

__attribute__((aligned(8), used))
struct target_obj *g_root_ptr = &g_target_obj;

__attribute__((aligned(8), used))
struct mid_obj *g_mid_ptr = &g_mid_obj;

__attribute__((aligned(8), used))
int (*g_fn_ptr)(int) = &helper_fn;

__attribute__((aligned(8), used))
struct target_obj *g_got_slot = &g_target_obj;

static char g_raw_buf[16] = "hello_raw";
__attribute__((aligned(8), used))
char *g_raw_ptr = g_raw_buf;

/* Read-only pointer table in .rodata (must be temporarily remapped RW then restored RO) */
__attribute__((section(".rodata.cdtest"), aligned(8), used))
struct target_obj * const g_ro_table[4] = {
	&g_target_obj,
	&g_target_obj,
	NULL,
	&g_target_obj
};

/* Thread-local storage (TLS) encrypted globals */
__attribute__((aligned(8), used))
__thread uint64_t g_tls_secret = 0x9988776655443322ULL;

__attribute__((aligned(8), used))
__thread struct target_obj *g_tls_ptr = &g_target_obj;

/* Reserved .crypdom_header + init records (populated post-link by patch_m5_table.py) */
struct m5_crypdom_blob {
	crypdom_header_t hdr;
	crypdom_init_record_t recs[16];
} __attribute__((aligned(8)));

__attribute__((section(".crypdom_header"), aligned(8), used))
const struct m5_crypdom_blob g_crypdom_blob = {
	.hdr = { CRYPDOM_MAGIC, CRYPDOM_VERSION, 0, 0, 0, 0, 0 }
};

/* Inline CrypDom load helpers */
static inline uintptr_t cd_pc_tag_addr(const void *p) {
	uintptr_t pc_reg, pc_raw, raw_p, out;
	__asm__ __volatile__(
	    "auipc %0, 0\n\t"
	    ".insn r 0x5b, 0, 1, %1, %0, x0\n\t"
	    "sub   %0, %0, %1\n\t"
	    ".insn r 0x5b, 0, 1, %2, %4, x0\n\t"
	    "add   %3, %0, %2\n\t"
	    : "=&r"(pc_reg), "=&r"(pc_raw), "=&r"(raw_p), "=&r"(out)
	    : "r"(p));
	return out;
}

static inline uintptr_t cd_tp_tag_addr(const void *p) {
	uintptr_t tp_z, tp_raw, raw_p, out;
	__asm__ __volatile__(
	    ".insn r 0x5b, 0, 1, %1, tp, x0\n\t"
	    "sub   %0, tp, %1\n\t"
	    ".insn r 0x5b, 0, 1, %2, %4, x0\n\t"
	    "add   %3, %0, %2\n\t"
	    : "=&r"(tp_z), "=&r"(tp_raw), "=&r"(raw_p), "=&r"(out)
	    : "r"(p));
	return out;
}

static inline uint64_t cd_lf_d_fid0(uintptr_t tagged_p) {
	uint64_t v;
	__asm__ __volatile__(".insn i 0x0b, 0, %0, %1, 0" : "=r"(v) : "r"(tagged_p) : "memory");
	return v;
}

static inline uintptr_t cd_lf_c_fid(uintptr_t tagged_p, int fid) {
	uintptr_t v = 0;
	switch (fid) {
	case 0: __asm__ __volatile__(".insn i 0x0b, 1, %0, %1, 0" : "=r"(v) : "r"(tagged_p) : "memory"); break;
	case 1: __asm__ __volatile__(".insn i 0x0b, 1, %0, %1, 1" : "=r"(v) : "r"(tagged_p) : "memory"); break;
	case 2: __asm__ __volatile__(".insn i 0x0b, 1, %0, %1, 2" : "=r"(v) : "r"(tagged_p) : "memory"); break;
	case 4: __asm__ __volatile__(".insn i 0x0b, 1, %0, %1, 4" : "=r"(v) : "r"(tagged_p) : "memory"); break;
	}
	return v;
}

static inline uint64_t cd_debug_sr(uintptr_t reg) {
	uint64_t sr;
	__asm__ __volatile__(".insn i 0x5b, 7, %0, %1, 3" : "=r"(sr) : "r"(reg));
	return sr;
}

static inline uint64_t cd_debug_pc_sr(void) {
	uint64_t sr;
	__asm__ __volatile__(".insn i 0x5b, 7, %0, x0, 4" : "=r"(sr));
	return sr;
}

static int g_failures = 0;
#define CHECK(cond, fmt, ...) do { \
	if (!(cond)) { \
		fprintf(stderr, "[FAIL] " fmt "\n", ##__VA_ARGS__); \
		g_failures++; \
	} else { \
		printf("[PASS] " fmt "\n", ##__VA_ARGS__); \
	} \
} while (0)

int main(void) {
	(void)g_cdefs_raw_check;
	(void)g_cdefs_rand_check;

	printf("=== M5 CrypDom rtld-elf Loader Gate ===\n");

	/* T1: libc elf_aux_info(AT_CRYPDOM_HEADER) */
	void *hdr = NULL;
	int aux_rc = elf_aux_info(AT_CRYPDOM_HEADER, &hdr, sizeof(hdr));
	CHECK(aux_rc == 0 && hdr == (void *)&g_crypdom_blob.hdr,
	    "T1: libc elf_aux_info(AT_CRYPDOM_HEADER) returns exact header (%p)", hdr);

	/* T2: Global pointer (F_DP) -> Global __rand/encrypted scalar (F_D) */
	uint64_t raw_root = *(const volatile uint64_t *)&g_root_ptr;
	uint64_t raw_secret = *(const volatile uint64_t *)&g_target_obj.secret;
	CHECK(raw_root != (uint64_t)(uintptr_t)&g_target_obj &&
	      raw_secret != 0xDEADBEEFCAFE1234ULL,
	    "T2a: Globals are ciphertext in memory at main() entry (raw_root=0x%lx raw_secret=0x%lx)",
	    (unsigned long)raw_root, (unsigned long)raw_secret);

	/* Atomic load chain: LF.C(pc_base(&g_root_ptr), F_DP) -> LF.D(ptr, F_D) */
	uintptr_t target_va = 0;
	uint64_t target_sr = 0;
	uint64_t dec_secret = 0;
	{
		uintptr_t b = cd_pc_tag_addr(&g_root_ptr);
		uintptr_t p = cd_lf_c_fid(b, CRYPDOM_FID_DP);
		target_va = p;
		target_sr = cd_debug_sr(p);
		dec_secret = cd_lf_d_fid0(p);
	}
	CHECK(target_va == (uintptr_t)&g_target_obj &&
	      (target_sr & (1ULL << 25)) != 0 &&
	      dec_secret == 0xDEADBEEFCAFE1234ULL,
	    "T2b: LF.C(F_DP) -> LF.D(F_D) decrypts global secret (sr=0x%lx val=0x%lx)",
	    (unsigned long)target_sr, (unsigned long)dec_secret);

	/* T3: Two-level pointer chain g_mid_ptr (OID2) -> g_mid_obj.next (OID1) -> g_target_obj.secret */
	uint64_t mid_sr = 0, chain_secret = 0, wrong_domain_val = 0;
	{
		uintptr_t b0 = cd_pc_tag_addr(&g_mid_ptr);
		uintptr_t mid_p = cd_lf_c_fid(b0, CRYPDOM_FID_DP);
		mid_sr = cd_debug_sr(mid_p);
		uintptr_t tgt_p = cd_lf_c_fid(mid_p, CRYPDOM_FID_DP);
		chain_secret = cd_lf_d_fid0(tgt_p);

		/* Forge pointer to g_target_obj using mid_p's OID_2 (wrong domain!) */
		uintptr_t mid_zero, mid_raw, tgt_raw, forged;
		__asm__ __volatile__(
		    ".insn r 0x5b, 0, 1, %1, %4, x0\n\t"
		    "sub   %0, %4, %1\n\t"
		    ".insn r 0x5b, 0, 1, %2, %5, x0\n\t"
		    "add   %3, %0, %2\n\t"
		    : "=&r"(mid_zero), "=&r"(mid_raw), "=&r"(tgt_raw), "=&r"(forged)
		    : "r"(mid_p), "r"(&g_target_obj));
		wrong_domain_val = cd_lf_d_fid0(forged);
	}
	CHECK(mid_sr != target_sr && (mid_sr & (1ULL << 25)) != 0 &&
	      chain_secret == 0xDEADBEEFCAFE1234ULL &&
	      wrong_domain_val != 0xDEADBEEFCAFE1234ULL,
	    "T3: 2-level domain chain OID2(0x%lx)!=OID1(0x%lx), valid=0x%lx, forged=0x%lx",
	    (unsigned long)mid_sr, (unsigned long)target_sr,
	    (unsigned long)chain_secret, (unsigned long)wrong_domain_val);

	/* T4: Function pointer (F_CP, target_id=PC) */
	uint64_t fn_sr = 0, pc_sr = cd_debug_pc_sr();
	int (*dec_fn)(int) = NULL;
	{
		uintptr_t b = cd_pc_tag_addr(&g_fn_ptr);
		uintptr_t fp = cd_lf_c_fid(b, CRYPDOM_FID_CP);
		fn_sr = cd_debug_sr(fp);
		dec_fn = (int (*)(int))fp;
	}
	CHECK(dec_fn == &helper_fn && fn_sr == pc_sr && dec_fn(21) == 42,
	    "T4: Function pointer (F_CP) decrypts with PC_SR (0x%lx==0x%lx) and calls cleanly",
	    (unsigned long)fn_sr, (unsigned long)pc_sr);

	/* T5: .rodata pointer table (encrypted + NULL preserved + PROT_READ restored) */
	int ro_ok = 1;
	for (int idx = 0; idx < 4; idx++) {
		uintptr_t b = cd_pc_tag_addr(&g_ro_table[idx]);
		uintptr_t p = cd_lf_c_fid(b, CRYPDOM_FID_DP);
		uint64_t sr = cd_debug_sr(p);
		if (idx == 2) {
			if (p != 0 || sr != 0) ro_ok = 0;
		} else {
			uint64_t v = cd_lf_d_fid0(p);
			if (p != (uintptr_t)&g_target_obj || sr != target_sr ||
			    v != 0xDEADBEEFCAFE1234ULL)
				ro_ok = 0;
		}
	}
	CHECK(ro_ok, "T5a: .rodata pointer table [obj, obj, NULL, obj] encrypted & decrypted cleanly");

	pid_t ro_pid = fork();
	if (ro_pid == 0) {
		/* Attempt to write to .rodata — must fault with SIGSEGV/SIGBUS! */
		*(volatile uint64_t *)(uintptr_t)&g_ro_table[0] = 0x12345678ULL;
		_exit(42);
	}
	int ro_st = 0;
	waitpid(ro_pid, &ro_st, 0);
	CHECK(WIFSIGNALED(ro_st) && (WTERMSIG(ro_st) == SIGSEGV || WTERMSIG(ro_st) == SIGBUS),
	    "T5b: .rodata PROT_READ faithfully restored after rtld-elf encryption (sig=%d)",
	    WIFSIGNALED(ro_st) ? WTERMSIG(ro_st) : 0);

	/* T6: GOT slot (F_GP = 4) */
	uint64_t got_secret = 0;
	{
		uintptr_t b = cd_pc_tag_addr(&g_got_slot);
		uintptr_t p = cd_lf_c_fid(b, CRYPDOM_FID_GP);
		got_secret = cd_lf_d_fid0(p);
	}
	CHECK(got_secret == 0xDEADBEEFCAFE1234ULL,
	    "T6: GOT entry (F_GP=4) decrypts pointer & pointee secret (0x%lx)",
	    (unsigned long)got_secret);

	/* T7: TLS encrypted scalar & pointer (obj_id = CRYPDOM_OBJ_TLS) */
	uint64_t raw_tls_secret = *(const volatile uint64_t *)&g_tls_secret;
	uint64_t dec_tls_secret = 0, dec_tls_ptr_secret = 0;
	{
		uintptr_t bt0 = cd_tp_tag_addr(&g_tls_secret);
		dec_tls_secret = cd_lf_d_fid0(bt0);

		uintptr_t bt1 = cd_tp_tag_addr(&g_tls_ptr);
		uintptr_t tp_tgt = cd_lf_c_fid(bt1, CRYPDOM_FID_DP);
		dec_tls_ptr_secret = cd_lf_d_fid0(tp_tgt);
	}
	CHECK(raw_tls_secret != 0x9988776655443322ULL &&
	      dec_tls_secret == 0x9988776655443322ULL &&
	      dec_tls_ptr_secret == 0xDEADBEEFCAFE1234ULL,
	    "T7: TLS encrypted scalar (0x%lx) and TLS->global pointer chain (0x%lx)",
	    (unsigned long)dec_tls_secret, (unsigned long)dec_tls_ptr_secret);

	/* T8: External __raw pointer stored via SF.D / loaded via LF.D (V=0) */
	uintptr_t dec_raw_va = 0;
	uint64_t dec_raw_sr = 0;
	{
		uintptr_t b = cd_pc_tag_addr(&g_raw_ptr);
		uintptr_t rp = (uintptr_t)cd_lf_d_fid0(b);
		dec_raw_va = rp;
		dec_raw_sr = cd_debug_sr(rp);
	}
	CHECK(dec_raw_va == (uintptr_t)g_raw_buf && dec_raw_sr == 0 &&
	      strcmp((const char *)dec_raw_va, "hello_raw") == 0,
	    "T8: External __raw pointer decrypts via LF.D with V=0 (sr=0x%lx str=%s)",
	    (unsigned long)dec_raw_sr, (const char *)dec_raw_va);

	printf("=== M5 Summary: %s (failures=%d) ===\n",
	    g_failures == 0 ? "ALL PASS" : "FAILED", g_failures);
	return g_failures ? 1 : 0;
}
