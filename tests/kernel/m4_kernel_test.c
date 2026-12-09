/*
 * M4 Kernel Gate Test Suite for CrypDom FreeBSD 16.0
 *
 * Tests:
 *  1. PT_RISCV_CRYPDOM -> AT_CRYPDOM_HEADER + auto CDCSR.EN=1 + PC_SR/SP_SR
 *     (and non-CrypDom binary has EN=0)
 *  2. Multi-process SMP context-switch isolation (SKEY + ShadowRegs preserved)
 *  3. fork() SKEY/ShadowReg inheritance + fresh PRNG re-seeding
 *  4. SIGUSR1 delivery (handler runs in EN=1) + sigreturn restores ShadowRegs
 *  5. Tampered sf_crypdom_enc on signal stack -> immediate SIGSEGV in sigreturn
 *  6. CAUSE_CRYPDOM_FAULT (24) -> SIGSEGV with si_code == SEGV_CRYPDOM (100)
 *  7. ptrace(PT_GETREGSET / PT_SETREGSET, NT_RISCV_CRYPDOM)
 */

#include <sys/types.h>
#include <sys/auxv.h>
#include <sys/ptrace.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <sys/elf.h>
#include <sys/crypdom.h>
#include <machine/frame.h>
#include <errno.h>
#include <sched.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef AT_CRYPDOM_HEADER
#define AT_CRYPDOM_HEADER 40
#endif
#ifndef NT_RISCV_CRYPDOM
#define NT_RISCV_CRYPDOM 0x902
#endif
#ifndef SEGV_CRYPDOM
#define SEGV_CRYPDOM 100
#endif

/* Valid empty crypdom_header_t (48 bytes, placed in PT_RISCV_CRYPDOM by patcher) */
#ifdef BUILD_CRYPDOM_ELF
__attribute__((section(".crypdom_header"), aligned(8), used))
const crypdom_header_t g_crypdom_dummy_hdr = {
	.magic = CRYPDOM_MAGIC,
	.version = CRYPDOM_VERSION,
	.id_count = 0,
	.got_offset = 0,
	.got_count = 0,
	.record_offset = 0,
	.record_count = 0,
};
#endif

/* Inline CrypDom instruction wrappers (OPC_CUSTOM_0=0x0b, OPC_CUSTOM_2=0x5b) */
static inline void *cd_setoid(void *p) {
	void *r;
	__asm__ __volatile__(".insn r 0x5b, 0, 0, %0, %1, x0" : "=r"(r) : "r"(p));
	return r;
}

static inline void *cd_rstoid(void *p) {
	void *r;
	__asm__ __volatile__(".insn r 0x5b, 0, 1, %0, %1, x0" : "=r"(r) : "r"(p));
	return r;
}

static inline void cd_sf_d(uint64_t *p, uint64_t v) {
	__asm__ __volatile__(".insn s 0x0b, 2, %0, 0(%1)" : : "r"(v), "r"(p) : "memory");
}

static inline uint64_t cd_lf_d(const uint64_t *p) {
	uint64_t v;
	__asm__ __volatile__(".insn i 0x0b, 0, %0, %1, 0" : "=r"(v) : "r"(p) : "memory");
	return v;
}

static inline long cd_switchs_call0(void *fn) {
	register long a0 __asm__("a0");
	register void *t0 __asm__("t0") = fn;
	__asm__ __volatile__(
	    ".insn r 0x5b, 4, 0, ra, %1, x0"
	    : "=r"(a0), "+r"(t0)
	    :
	    : "ra", "t1", "t2", "t3", "t4", "t5", "t6",
	      "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
	return a0;
}

static inline long cd_switchs_call1(void *fn, long arg0) {
	register long a0 __asm__("a0") = arg0;
	register void *t0 __asm__("t0") = fn;
	__asm__ __volatile__(
	    ".insn r 0x5b, 4, 0, ra, %1, x0"
	    : "+r"(a0), "+r"(t0)
	    :
	    : "ra", "t1", "t2", "t3", "t4", "t5", "t6",
	      "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
	return a0;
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

extern char **environ;

/* Walk raw kernel-provided auxv vector directly (independent of libc auxv switch) */
static int find_raw_auxv(long type, uintptr_t *out) {
	char **p = environ;
	while (*p != NULL)
		p++;
	Elf_Auxinfo *aux = (Elf_Auxinfo *)(p + 1);
	for (; aux->a_type != AT_NULL; aux++) {
		if (aux->a_type == type) {
			*out = (uintptr_t)aux->a_un.a_val;
			return 0;
		}
	}
	return ENOENT;
}

/* ---- Test 1: auxv AT_CRYPDOM_HEADER ---- */
static void test_auxv(int expect_crypdom) {
	uintptr_t hdr = 0;
	int rc = find_raw_auxv(AT_CRYPDOM_HEADER, &hdr);
	if (expect_crypdom) {
		CHECK(rc == 0 && hdr != 0,
		    "T1a: AT_CRYPDOM_HEADER present (rc=%d hdr=0x%lx)", rc, (unsigned long)hdr);
	} else {
		CHECK(rc == ENOENT && hdr == 0,
		    "T1b: Non-CrypDom binary has no AT_CRYPDOM_HEADER (rc=%d)", rc);
	}
}

/* ---- Test 2: Multi-process SMP context-switch isolation ---- */
static void test_ctx_switch_isolation(void) {
	const int nkids = 4;
	pid_t kids[4];

	for (int k = 0; k < nkids; k++) {
		pid_t pid = fork();
		if (pid == 0) {
			uint64_t __attribute__((aligned(8))) buf[4] = {0, 0, 0, 0};
			register uint64_t *p __asm__("s2") = (uint64_t *)cd_setoid(buf);
			uint64_t magic = 0xA000000000000001ULL + (uint64_t)k * 0x111111111111ULL;
			cd_sf_d(p, magic);
			/* Raw memory must NOT equal plaintext! */
			if (buf[0] == magic)
				_exit(11);
			for (int iter = 0; iter < 200; iter++) {
				if ((iter & 7) == 0)
					(void)cd_switchs_call0((void *)sched_yield);
				uint64_t got = cd_lf_d(p);
				if (got != magic)
					_exit(12);
				magic ^= 0x55AA33CC771199EEULL;
				cd_sf_d(p, magic);
			}
			_exit(0);
		}
		kids[k] = pid;
	}

	int ok = 1;
	for (int k = 0; k < nkids; k++) {
		int st = 0;
		waitpid(kids[k], &st, 0);
		if (!WIFEXITED(st) || WEXITSTATUS(st) != 0)
			ok = 0;
	}
	CHECK(ok, "T2: 4 concurrent processes preserve SKEY & ShadowRegs across 200 SMP switches");
}

/* ---- Test 3: fork() SKEY inheritance + PRNG re-seeding ---- */
static void test_fork_inherit_and_prng(void) {
	uint64_t __attribute__((aligned(8))) slot = 0;
	uint64_t __attribute__((aligned(8))) prng_slot = 0;
	const uint64_t val = 0x1122334455667788ULL;
	int pipefd[2];
	if (pipe(pipefd) != 0) {
		g_failures++;
		return;
	}

	register uint64_t *p __asm__("s3") = (uint64_t *)cd_setoid(&slot);
	cd_sf_d(p, val);

	pid_t pid = (pid_t)cd_switchs_call0((void *)fork);
	if (pid == 0) {
		(void)cd_switchs_call1((void *)close, pipefd[0]);
		/* 3a: Child must decrypt parent's ciphertext with inherited SKEY + s3 ShadowReg */
		uint64_t got = cd_lf_d(p);
		/* 3b: Child allocates a fresh OID and encrypts known plaintext into prng_slot */
		uint64_t *cp = (uint64_t *)cd_setoid(&prng_slot);
		cd_sf_d(cp, 0xDEADBEEFCAFEBABEULL);
		uint64_t child_ct = *(volatile uint64_t *)&prng_slot;
		uint64_t msg[2] = { got, child_ct };
		(void)write(pipefd[1], msg, sizeof(msg));
		close(pipefd[1]);
		_exit(0);
	}
	close(pipefd[1]);

	/* Parent also allocates a fresh OID at the exact same VA & plaintext */
	uint64_t *pp = (uint64_t *)cd_setoid(&prng_slot);
	cd_sf_d(pp, 0xDEADBEEFCAFEBABEULL);
	uint64_t parent_ct = *(volatile uint64_t *)&prng_slot;

	uint64_t msg[2] = {0, 0};
	ssize_t n = read(pipefd[0], msg, sizeof(msg));
	close(pipefd[0]);
	int st = 0;
	waitpid(pid, &st, 0);

	CHECK(n == sizeof(msg) && msg[0] == val,
	    "T3a: fork() child inherits SKEY & ShadowRegs (got=0x%lx)", (unsigned long)msg[0]);
	CHECK(n == sizeof(msg) && msg[1] != parent_ct,
	    "T3b: fork() re-seeds PRNG (parent_ct=0x%lx != child_ct=0x%lx)",
	    (unsigned long)parent_ct, (unsigned long)msg[1]);
}

/* ---- Test 4 & 5: Signal delivery, sigreturn restore, and tamper detection ---- */
static volatile int g_sig_ran = 0;
static volatile int g_sig_crypdom_ok = 0;
static volatile int g_do_tamper = 0;

static void sigusr1_handler(int sig, siginfo_t *si, void *uap) {
	(void)sig;
	(void)si;
	g_sig_ran = 1;

	/* Verify handler itself executes cleanly in EN=1 using CrypDom */
	uint64_t __attribute__((aligned(8))) local_v = 0;
	uint64_t *lp = (uint64_t *)cd_setoid(&local_v);
	cd_sf_d(lp, 0x7766554433221100ULL);
	if (*(volatile uint64_t *)&local_v != 0x7766554433221100ULL &&
	    cd_lf_d(lp) == 0x7766554433221100ULL) {
		g_sig_crypdom_ok = 1;
	}

	if (g_do_tamper > 0) {
		/* Flip 1 bit in sf_crypdom_enc[g_do_tamper - 1] */
		char *enc_addr = (char *)uap +
		    (offsetof(struct sigframe, sf_crypdom_enc) -
		     offsetof(struct sigframe, sf_uc));
		((volatile uint64_t *)enc_addr)[g_do_tamper - 1] ^= 1ULL;
	}
}

static void test_signals(void) {
	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_sigaction = sigusr1_handler;
	sa.sa_flags = SA_SIGINFO;
	sigaction(SIGUSR1, &sa, NULL);

	uint64_t __attribute__((aligned(8))) slot = 0;
	const uint64_t secret = 0xCAFEBABE12345678ULL;
	register uint64_t *p __asm__("s4") = (uint64_t *)cd_setoid(&slot);
	cd_sf_d(p, secret);

	g_sig_ran = 0;
	g_sig_crypdom_ok = 0;
	g_do_tamper = 0;
	(void)cd_switchs_call1((void *)raise, SIGUSR1);

	uint64_t after = cd_lf_d(p);
	CHECK(g_sig_ran && g_sig_crypdom_ok && after == secret,
	    "T4: SIGUSR1 runs in EN=1 and sigreturn restores exact ShadowRegs (after=0x%lx)",
	    (unsigned long)after);

	/* T5: Tamper tests across word 0, middle word 10, and MAC word 19 */
	static const int tamper_words[3] = { 0, 10, 19 };
	int tamper_ok = 1;
	for (int i = 0; i < 3; i++) {
		pid_t pid = fork();
		if (pid == 0) {
			g_do_tamper = tamper_words[i] + 1;
			raise(SIGUSR1);
			/* Should NEVER reach here — kernel sigreturn must kill us with SIGSEGV */
			_exit(42);
		}
		int st = 0;
		waitpid(pid, &st, 0);
		if (!(WIFSIGNALED(st) && WTERMSIG(st) == SIGSEGV))
			tamper_ok = 0;
	}
	CHECK(tamper_ok,
	    "T5: Tampering sf_crypdom_enc[0,10,19] triggers immediate SIGSEGV in all 3 cases");
}

/* ---- Test 6: CAUSE_CRYPDOM_FAULT -> SIGSEGV with SEGV_CRYPDOM (100) ---- */
static volatile uintptr_t g_expect_fault_va = 0;

static void sigsegv_crypdom_handler(int sig, siginfo_t *si, void *uap) {
	(void)uap;
	if (sig == SIGSEGV && si->si_code == SEGV_CRYPDOM &&
	    (uintptr_t)si->si_addr == g_expect_fault_va) {
		_exit(0);
	}
	_exit(99);
}

static void test_crypdom_fault_signal(void) {
	pid_t pid = fork();
	if (pid == 0) {
		struct sigaction sa;
		memset(&sa, 0, sizeof(sa));
		sa.sa_sigaction = sigsegv_crypdom_handler;
		sa.sa_flags = SA_SIGINFO;
		sigaction(SIGSEGV, &sa, NULL);

		uint64_t __attribute__((aligned(8))) slot = 0;
		g_expect_fault_va = (uintptr_t)&slot;
		uint64_t *raw = (uint64_t *)cd_rstoid(&slot);
		/* Dereferencing V=0 pointer via LF.D MUST raise CAUSE_CRYPDOM_FAULT (24) */
		volatile uint64_t v = cd_lf_d(raw);
		(void)v;
		_exit(88);
	}
	int st = 0;
	waitpid(pid, &st, 0);
	CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 0,
	    "T6: CAUSE_CRYPDOM_FAULT delivers SIGSEGV with si_code==SEGV_CRYPDOM(100) & stval==VA");
}

/* ---- Test 7: ptrace(PT_GETREGSET / PT_SETREGSET, NT_RISCV_CRYPDOM) ---- */
static void test_ptrace_regset(void) {
	pid_t pid = fork();
	if (pid == 0) {
		if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0)
			_exit(71);
		uint64_t __attribute__((aligned(8))) slot = 0;
		register uint64_t *p __asm__("s5") = (uint64_t *)cd_setoid(&slot);
		__asm__ __volatile__("" : "+r"(p));
		raise(SIGTRAP);
		_exit(0);
	}

	int st = 0;
	waitpid(pid, &st, 0);
	if (!WIFSTOPPED(st)) {
		CHECK(0, "T7: child stopped on SIGTRAP");
		return;
	}

	struct riscv_crypdom_regset rs;
	memset(&rs, 0, sizeof(rs));
	struct iovec iov = { .iov_base = &rs, .iov_len = sizeof(rs) };
	int rc = ptrace(PT_GETREGSET, pid, (caddr_t)&iov, NT_RISCV_CRYPDOM);
	CHECK(rc == 0 && iov.iov_len == sizeof(rs) &&
	    rs.cdcsr == 1 &&
	    (rs.pc_sr & (1U << 25)) != 0 && (rs.pc_sr & 0x1ffffffU) != 0 &&
	    (rs.gpr_sr[21] & (1U << 25)) != 0 && (rs.gpr_sr[21] & 0x1ffffffU) != 0,
	    "T7a: PT_GETREGSET(NT_RISCV_CRYPDOM) cdcsr=%lu pc_sr=0x%x s5_sr=0x%x",
	    (unsigned long)rs.cdcsr, rs.pc_sr, rs.gpr_sr[21]);

	/* Modify s6 (x22) via PT_SETREGSET and read back */
	const uint32_t synthetic_sr = (1U << 25) | 0x0012345U;
	rs.gpr_sr[22] = synthetic_sr;
	iov.iov_base = &rs;
	iov.iov_len = sizeof(rs);
	int rc_set = ptrace(PT_SETREGSET, pid, (caddr_t)&iov, NT_RISCV_CRYPDOM);

	struct riscv_crypdom_regset rs2;
	memset(&rs2, 0, sizeof(rs2));
	struct iovec iov2 = { .iov_base = &rs2, .iov_len = sizeof(rs2) };
	int rc_get2 = ptrace(PT_GETREGSET, pid, (caddr_t)&iov2, NT_RISCV_CRYPDOM);
	CHECK(rc_set == 0 && rc_get2 == 0 && rs2.gpr_sr[22] == synthetic_sr,
	    "T7b: PT_SETREGSET round-trip s6_sr=0x%x (expected 0x%x)",
	    rs2.gpr_sr[22], synthetic_sr);

	ptrace(PT_CONTINUE, pid, (caddr_t)1, 0);
	waitpid(pid, &st, 0);
}

/* ---- Non-CrypDom check via ptrace ---- */
static void test_plain_binary_en0(const char *plain_path) {
	pid_t pid = fork();
	if (pid == 0) {
		ptrace(PT_TRACE_ME, 0, NULL, 0);
		execl(plain_path, plain_path, "--plain-check", NULL);
		_exit(127);
	}
	int st = 0;
	waitpid(pid, &st, 0); /* stopped at execve */
	struct riscv_crypdom_regset rs;
	memset(&rs, 0xff, sizeof(rs));
	struct iovec iov = { .iov_base = &rs, .iov_len = sizeof(rs) };
	int rc = ptrace(PT_GETREGSET, pid, (caddr_t)&iov, NT_RISCV_CRYPDOM);
	CHECK(rc == 0 && rs.cdcsr == 0 && rs.pc_sr == 0,
	    "T1c: Non-CrypDom ELF starts with CDCSR.EN=0 & pc_sr=0 (cdcsr=%lu pc_sr=0x%x)",
	    (unsigned long)rs.cdcsr, rs.pc_sr);
	ptrace(PT_CONTINUE, pid, (caddr_t)1, 0);
	waitpid(pid, &st, 0);
	CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 0,
	    "T1d: Non-CrypDom ELF self-check exited cleanly (rc=%d)",
	    WIFEXITED(st) ? WEXITSTATUS(st) : -1);
}

int main(int argc, char **argv) {
	if (argc > 1 && strcmp(argv[1], "--plain-check") == 0) {
		test_auxv(0);
		return g_failures ? 1 : 0;
	}

	printf("=== M4 CrypDom FreeBSD Kernel Gate ===\n");
	test_auxv(1);
	if (argc > 1)
		test_plain_binary_en0(argv[1]);
	test_ctx_switch_isolation();
	test_fork_inherit_and_prng();
	test_signals();
	test_crypdom_fault_signal();
	test_ptrace_regset();

	printf("=== M4 Summary: %s (failures=%d) ===\n",
	    g_failures == 0 ? "ALL PASS" : "FAILED", g_failures);
	return g_failures ? 1 : 0;
}
