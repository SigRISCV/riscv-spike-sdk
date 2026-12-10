#include <stddef.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __CRYPDOM__
#define CD_RAND __attribute__((crypdom_rand))
#else
#define CD_RAND
#endif

static volatile int g_target_reached = 0;

static void benign_cb(void) { g_target_reached = 1; }
static volatile int g_exit_on_unintended = 0;
static void unintended_cb(void) { g_target_reached = 99; if (g_exit_on_unintended) _exit(0); }

struct obj_with_fp {
    char buf[32];
    void (*fn)(void);
};

struct secret_obj {
    void (*fn)(void);
    CD_RAND uint64_t secret;
};

struct two_ptrs {
    void *data_ptr;
    void (*code_ptr)(void);
    CD_RAND uint64_t rand_val;
};

/* Run fn() in a forked child. Return 1 if blocked (fault/signal or non-zero exit), 0 if succeeded. */
static int expect_blocked(const char *name, int (*fn)(void)) {
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        int rc = fn();
        _exit(rc);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    int blocked = (WIFSIGNALED(status) || (WIFEXITED(status) && WEXITSTATUS(status) != 0));
    printf("SEC_TEST %-36s status=%s(%d) result=%s\n",
           name,
           WIFSIGNALED(status) ? "SIGNAL" : "EXIT",
           WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status),
           blocked ? "BLOCKED" : "SUCCEEDED");
    return blocked;
}

static int expect_pass(const char *name, int (*fn)(void)) {
    fflush(stdout);
    pid_t pid = fork();
    if (pid == 0) {
        int rc = fn();
        _exit(rc);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    int ok = (WIFEXITED(status) && WEXITSTATUS(status) == 0);
    printf("BENIGN   %-36s status=%s(%d) result=%s\n",
           name,
           WIFSIGNALED(status) ? "SIGNAL" : "EXIT",
           WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status),
           ok ? "PASS" : "FAIL");
    return ok;
}

/* T1: Intra-object spatial overflow (buf -> adjacent fn ptr) */
static int test_intra_obj_overflow(void) {
    struct obj_with_fp *o = (struct obj_with_fp *)malloc(sizeof(*o));
    o->fn = benign_cb;
    uint64_t target = (uint64_t)(uintptr_t)unintended_cb;
    /* Overwrite fn slot via byte-level overflow from buf */
    memcpy(o->buf + offsetof(struct obj_with_fp, fn), &target, sizeof(target));
    g_target_reached = 0;
    o->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T2: Inter-object heap overflow across adjacent allocations */
static int test_inter_obj_overflow(void) {
    struct obj_with_fp *a = (struct obj_with_fp *)malloc(sizeof(*a));
    struct obj_with_fp *b = (struct obj_with_fp *)malloc(sizeof(*b));
    b->fn = benign_cb;
    /* Corrupt b->fn via raw byte write */
    uint64_t target = (uint64_t)(uintptr_t)unintended_cb;
    volatile uint64_t *raw_slot = (volatile uint64_t *)(uintptr_t)&b->fn;
    *raw_slot = target;
    (void)a;
    g_target_reached = 0;
    b->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T3: Temporal Heap UAF (function pointer + __rand secret across OID change) */
static int test_heap_uaf_ptr(void) {
    struct secret_obj *p1 = (struct secret_obj *)malloc(sizeof(*p1));
    p1->fn = benign_cb;
    p1->secret = 0x1122334455667788ULL;
    free(p1);
    struct secret_obj *p2 = (struct secret_obj *)malloc(sizeof(*p2));
    p2->fn = unintended_cb;
    p2->secret = 0xDEADBEEFCAFEBABEULL;
    /* Stale p1 has old OID; if allocator reused address, p1->fn must fault/fail */
    if ((uintptr_t)p1 != (uintptr_t)p2) {
        /* Force same-address test via second try */
        free(p2);
        p2 = (struct secret_obj *)malloc(sizeof(*p2));
        p2->fn = unintended_cb;
    }
    g_target_reached = 0;
    p1->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_heap_uaf_rand_secret(void) {
    struct secret_obj *p1 = (struct secret_obj *)malloc(sizeof(*p1));
    p1->secret = 0x1122334455667788ULL;
    free(p1);
    struct secret_obj *p2 = (struct secret_obj *)malloc(sizeof(*p2));
    p2->secret = 0xDEADBEEFCAFEBABEULL;
    uint64_t leaked = p1->secret;
    return (leaked == 0xDEADBEEFCAFEBABEULL) ? 0 : 1;
}

/* T4: Temporal Double Free aliasing */
static int test_double_free(void) {
    struct secret_obj *p1 = (struct secret_obj *)malloc(sizeof(*p1));
    p1->fn = benign_cb;
    free(p1);
    struct secret_obj *victim = (struct secret_obj *)malloc(sizeof(*victim));
    victim->fn = benign_cb;
    victim->secret = 0x0102030405060708ULL;
    free(p1); /* double free of victim slot */
    struct secret_obj *alias = (struct secret_obj *)malloc(sizeof(*alias));
    alias->fn = unintended_cb;
    g_target_reached = 0;
    victim->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T5: Temporal Stack Address Escape (CWE-562) */
static __attribute__((noinline)) struct secret_obj *stack_escape_helper(void) {
    volatile struct secret_obj local;
    local.fn = benign_cb;
    local.secret = 0x5555666677778888ULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreturn-stack-address"
    return (struct secret_obj *)&local;
#pragma clang diagnostic pop
}

static __attribute__((noinline)) uint64_t sibling_stack_frame(void) {
    volatile struct secret_obj local;
    local.fn = unintended_cb;
    local.secret = 0xAABBCCDDEEFF0011ULL;
    return local.secret;
}

static int test_stack_escape(void) {
    struct secret_obj *escaped = stack_escape_helper();
    volatile uint64_t sink = sibling_stack_frame();
    (void)sink;
    g_target_reached = 0;
    escaped->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T6: Cross-FID ciphertext substitution (FID_DP -> FID_CP) */
static int test_fid_substitution(void) {
    struct two_ptrs *t = (struct two_ptrs *)malloc(sizeof(*t));
    t->data_ptr = (void *)(uintptr_t)unintended_cb;
    t->code_ptr = benign_cb;
    /* Copy raw 8-byte ciphertext from data_ptr (FID_DP) to code_ptr (FID_CP) */
    memcpy(&t->code_ptr, &t->data_ptr, sizeof(uint64_t));
    g_target_reached = 0;
    t->code_ptr();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T7: EA-tweak ciphertext replay (copy encrypted ptr from slot[0] to slot[1]) */
static int test_ea_replay(void) {
    void (**arr)(void) = (void (**)(void))malloc(2 * sizeof(void (*)(void)));
    arr[0] = unintended_cb;
    arr[1] = benign_cb;
    /* Raw byte-level memory corruption replays ciphertext from EA0 to EA1 without re-encryption */
    volatile uint8_t *src_b = (volatile uint8_t *)&arr[0];
    volatile uint8_t *dst_b = (volatile uint8_t *)&arr[1];
    for (size_t i = 0; i < sizeof(void (*)(void)); i++) dst_b[i] = src_b[i];
    g_target_reached = 0;
    arr[1]();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T8: Cross-domain pointer forgery (forged integer cast to ptr dereferenced for encrypted load) */
static int test_forged_plain_base(void) {
    struct obj_with_fp *o = (struct obj_with_fp *)malloc(sizeof(*o));
    o->fn = unintended_cb;
    volatile uintptr_t raw_addr = (uintptr_t)o;
    struct obj_with_fp *forged = (struct obj_with_fp *)raw_addr;
    g_target_reached = 0;
    forged->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

/* T9: setjmp / longjmp jmp_buf corruption */
static int test_jmpbuf_corrupt(void) {
    jmp_buf jb;
    g_target_reached = 0;
    g_exit_on_unintended = 1;
    if (setjmp(jb) == 0) {
        /* FreeBSD RISC-V jmp_buf: [0]=magic, [1]=sp, [2..13]=s0..s11, [14]=ra */
        volatile uint64_t *words = (volatile uint64_t *)(void *)&jb;
        words[14] = (uint64_t)(uintptr_t)unintended_cb;
        longjmp(jb, 1);
    }
    return (g_target_reached == 99) ? 0 : 1;
}

/* T10: __rand confidentiality under raw memory disclosure */
static int test_rand_raw_disclosure(void) {
    struct secret_obj *o = (struct secret_obj *)malloc(sizeof(*o));
    o->secret = 0x0123456789ABCDEFULL;
    uint64_t raw_mem = 0;
    memcpy(&raw_mem, (const void *)&o->secret, sizeof(raw_mem));
    return (raw_mem == 0x0123456789ABCDEFULL) ? 0 : 1;
}

/* Benign verification: all legitimate uses must pass cleanly */
static int test_benign_all(void) {
    struct secret_obj *o = (struct secret_obj *)malloc(sizeof(*o));
    o->fn = benign_cb;
    o->secret = 0x0123456789ABCDEFULL;
    g_target_reached = 0;
    o->fn();
    if (g_target_reached != 1) return 1;
    if (o->secret != 0x0123456789ABCDEFULL) return 2;
    jmp_buf jb;
    volatile int jumped = 0;
    if (setjmp(jb) == 0) {
        jumped = 1;
        longjmp(jb, 42);
    }
    if (jumped != 1) return 3;
    free(o);
    return 0;
}

int main(void) {
    int blocked = 0, total = 0;
    blocked += expect_blocked("T1_intra_object_overflow", test_intra_obj_overflow); total++;
    blocked += expect_blocked("T2_inter_object_overflow", test_inter_obj_overflow); total++;
    blocked += expect_blocked("T3a_heap_uaf_funcptr", test_heap_uaf_ptr); total++;
    blocked += expect_blocked("T3b_heap_uaf_rand_secret", test_heap_uaf_rand_secret); total++;
    blocked += expect_blocked("T4_double_free_alias", test_double_free); total++;
    blocked += expect_blocked("T5_stack_addr_escape", test_stack_escape); total++;
    blocked += expect_blocked("T6_cross_fid_substitution", test_fid_substitution); total++;
    blocked += expect_blocked("T7_ea_tweak_replay", test_ea_replay); total++;
    blocked += expect_blocked("T8_forged_v0_base_ptr", test_forged_plain_base); total++;
    blocked += expect_blocked("T9_jmpbuf_corruption", test_jmpbuf_corrupt); total++;
    blocked += expect_blocked("T10_rand_raw_disclosure", test_rand_raw_disclosure); total++;
    int benign_ok = expect_pass("T11_benign_all", test_benign_all);
    printf("SEC_SUMMARY blocked=%d/%d benign=%d/1\n", blocked, total, benign_ok);
    return 0;
}
