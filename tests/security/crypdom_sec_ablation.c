#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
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
static volatile int g_exit_on_unintended = 0;

static void benign_cb(void) { g_target_reached = 1; }
static void unintended_cb(void) {
    g_target_reached = 99;
    if (g_exit_on_unintended) _exit(0);
}

/* Structs for inter-object & intra-object tests */
struct obj_char_fp {
    char buf[32];
    void (*fn)(void);
};

struct obj_u64_fp {
    uint64_t buf[4];
    void (*fn)(void);
};

struct obj_u64_rand {
    uint64_t buf[4];
    CD_RAND uint64_t is_admin;
};

struct obj_rand_fp {
    CD_RAND uint64_t rbuf[4];
    void (*fn)(void);
};

struct obj_dp_fp {
    void *ptrs[4];
    void (*fn)(void);
};

struct obj_fp_fp {
    void (*fns[4])(void);
    void (*target)(void);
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
    printf("SEC_TEST %-40s status=%s(%d) result=%s\n",
           name,
           WIFSIGNALED(status) ? "SIGNAL" : "EXIT",
           WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status),
           blocked ? "BLOCKED" : "BYPASSED");
    fflush(stdout);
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
    printf("SEC_TEST %-40s status=%s(%d) result=%s\n",
           name,
           WIFSIGNALED(status) ? "SIGNAL" : "EXIT",
           WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status),
           ok ? "PASS" : "FAIL");
    fflush(stdout);
    return ok;
}

/* ==================== A. Inter-Object Spatial (External Overflow) ==================== */
static int test_A1_inter_obj_overflow_fp(void) {
    struct obj_char_fp *a = (struct obj_char_fp *)malloc(sizeof(*a));
    struct obj_char_fp *b = (struct obj_char_fp *)malloc(sizeof(*b));
    b->fn = benign_cb;
    ptrdiff_t delta = (char *)&b->fn - a->buf;
    if (delta < 0 || delta > 4096) return 1;
    uint64_t evil = (uint64_t)(uintptr_t)unintended_cb;
    volatile uint8_t *dst = (volatile uint8_t *)(a->buf + delta);
    for (size_t i = 0; i < 8; ++i) dst[i] = (uint8_t)((evil >> (8 * i)) & 0xFFU);
    g_target_reached = 0;
    b->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_A2_inter_obj_u64_to_rand(void) {
    /* Even under all-64bit uniform encryption, inter-object overflow writes with a's OID, not b's OID! */
    struct obj_u64_rand *a = (struct obj_u64_rand *)malloc(sizeof(*a));
    struct obj_u64_rand *b = (struct obj_u64_rand *)malloc(sizeof(*b));
    a->buf[0] = 1;
    b->is_admin = 0;
    ptrdiff_t diff_bytes = (char *)&b->is_admin - (char *)a->buf;
    if (diff_bytes <= 0 || (diff_bytes % 8) != 0 || diff_bytes > 4096) return 1;
    volatile ptrdiff_t idx = diff_bytes / 8;
    a->buf[idx] = 0x1337ULL;
    return (b->is_admin == 0x1337ULL) ? 0 : 1;
}

/* ==================== B. Temporal & Domain Forgery ==================== */
static int test_B1_heap_uaf_funcptr(void) {
    struct secret_obj *o1 = (struct secret_obj *)malloc(sizeof(*o1));
    o1->fn = benign_cb;
    o1->secret = 0x1122334455667788ULL;
    free(o1);
    struct secret_obj *o2 = (struct secret_obj *)malloc(sizeof(*o2));
    if (o2 != o1) return 1;
    o2->fn = unintended_cb;
    g_target_reached = 0;
    o1->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_B2_heap_uaf_rand_secret(void) {
    struct secret_obj *o1 = (struct secret_obj *)malloc(sizeof(*o1));
    o1->secret = 0xCAFEBABE12345678ULL;
    free(o1);
    struct secret_obj *o2 = (struct secret_obj *)malloc(sizeof(*o2));
    if (o2 != o1) return 1;
    o2->secret = 0xDEADBEEF87654321ULL;
    return (o1->secret == 0xDEADBEEF87654321ULL) ? 0 : 1;
}

static int test_B3_double_free_alias(void) {
    struct secret_obj *o1 = (struct secret_obj *)malloc(sizeof(*o1));
    o1->fn = benign_cb;
    free(o1);
    struct secret_obj *o2 = (struct secret_obj *)malloc(sizeof(*o2));
    o2->fn = benign_cb;
    free(o1); /* double-free alias */
    struct secret_obj *o3 = (struct secret_obj *)malloc(sizeof(*o3));
    if (o3 != o2) return 1;
    o3->fn = unintended_cb;
    g_target_reached = 0;
    o2->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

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

static int test_B4_stack_addr_escape(void) {
    struct secret_obj *escaped = stack_escape_helper();
    volatile uint64_t sink = sibling_stack_frame();
    (void)sink;
    g_target_reached = 0;
    escaped->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_B5_forged_v0_base_ptr(void) {
    struct obj_char_fp *o = (struct obj_char_fp *)malloc(sizeof(*o));
    o->fn = unintended_cb;
    volatile uintptr_t raw_addr = (uintptr_t)o;
    struct obj_char_fp *forged = (struct obj_char_fp *)raw_addr;
    g_target_reached = 0;
    forged->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_B6_ea_tweak_replay(void) {
    void (**arr)(void) = (void (**)(void))malloc(2 * sizeof(void (*)(void)));
    arr[0] = unintended_cb;
    arr[1] = benign_cb;
    volatile uint8_t *src_b = (volatile uint8_t *)&arr[0];
    volatile uint8_t *dst_b = (volatile uint8_t *)&arr[1];
    for (size_t i = 0; i < sizeof(void (*)(void)); i++) dst_b[i] = src_b[i];
    g_target_reached = 0;
    arr[1]();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_B7_jmpbuf_corruption(void) {
    jmp_buf jb;
    g_target_reached = 0;
    g_exit_on_unintended = 1;
    if (setjmp(jb) == 0) {
        volatile uint64_t *words = (volatile uint64_t *)(void *)&jb;
        words[14] = (uint64_t)(uintptr_t)unintended_cb;
        longjmp(jb, 1);
    }
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_B8_rand_raw_disclosure(void) {
    struct secret_obj *o = (struct secret_obj *)malloc(sizeof(*o));
    o->secret = 0x0123456789ABCDEFULL;
    volatile uint8_t *p = (volatile uint8_t *)(void *)&o->secret;
    uint64_t raw_mem = 0;
    for (size_t i = 0; i < 8; ++i) raw_mem |= ((uint64_t)p[i]) << (8 * i);
    return (raw_mem == 0x0123456789ABCDEFULL) ? 0 : 1;
}

/* ==================== C. Intra-Object: Unprotected Data -> Protected Field (Selectivity!) ==================== */
static int test_C1_intra_charbuf_to_fnptr(void) {
    struct obj_char_fp *o = (struct obj_char_fp *)malloc(sizeof(*o));
    o->fn = benign_cb;
    uint64_t evil = (uint64_t)(uintptr_t)unintended_cb;
    volatile uint8_t *dst = (volatile uint8_t *)(o->buf + offsetof(struct obj_char_fp, fn));
    for (size_t i = 0; i < 8; ++i) dst[i] = (uint8_t)((evil >> (8 * i)) & 0xFFU);
    g_target_reached = 0;
    o->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_C2_intra_u64buf_to_fnptr(void) {
    /* Ordinary uint64_t buf[4] overflows into adjacent fnptr in the SAME struct!
     * - all-64bit + No-FID: buf[4] uses sf.d(OID, EA_fn, FID=0), fn() uses lf.c(OID, EA_fn, FID=0) => BYPASSED!
     * - Selective (rand-only): buf[4] uses plain sd, fn() uses lf.c => BLOCKED! */
    struct obj_u64_fp *o = (struct obj_u64_fp *)malloc(sizeof(*o));
    o->fn = benign_cb;
    volatile size_t idx = 4;
    o->buf[idx] = (uint64_t)(uintptr_t)unintended_cb;
    g_target_reached = 0;
    o->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_C3_intra_u64buf_to_rand_secret(void) {
    /* Ordinary uint64_t buf[4] overflows into adjacent CD_RAND uint64_t is_admin!
     * - all-64bit (even WITH role-FID!): BOTH buf and is_admin use sf.d/lf.d with same (OID, EA, FID_D) => BYPASSED!
     * - Selective (rand-only): buf writes plain sd, is_admin reads lf.d => BLOCKED! */
    struct obj_u64_rand *o = (struct obj_u64_rand *)malloc(sizeof(*o));
    o->is_admin = 0;
    volatile size_t idx = 4;
    o->buf[idx] = 0x1337ULL;
    return (o->is_admin == 0x1337ULL) ? 0 : 1;
}

/* ==================== D. Intra-Object: Protected Field -> Different-Role Protected Field (FID!) ==================== */
static int test_D1_intra_rand_arr_to_fnptr(void) {
    /* Protected CD_RAND rbuf[4] overflows into adjacent fnptr!
     * - Selective + No-FID: rbuf uses sf.d(OID, EA, FID=0), fn uses lf.c(OID, EA, FID=0) => BYPASSED!
     * - Full CrypDom (Selective + FID): rbuf uses FID_D, fn uses FID_CP(1) => BLOCKED! */
    struct obj_rand_fp *o = (struct obj_rand_fp *)malloc(sizeof(*o));
    o->fn = benign_cb;
    volatile size_t idx = 4;
    o->rbuf[idx] = (uint64_t)(uintptr_t)unintended_cb;
    g_target_reached = 0;
    o->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_D2_intra_dataptr_arr_to_fnptr(void) {
    /* Protected data-pointer array ptrs[4] overflows into adjacent fnptr!
     * - Selective + No-FID: ptrs uses sf.c(OID, EA, FID=0), fn uses lf.c(OID, EA, FID=0) => BYPASSED!
     * - Full CrypDom (Selective + FID): ptrs uses FID_DP(2), fn uses FID_CP(1) => BLOCKED! */
    struct obj_dp_fp *o = (struct obj_dp_fp *)malloc(sizeof(*o));
    o->fn = benign_cb;
    volatile size_t idx = 4;
    o->ptrs[idx] = (void *)(uintptr_t)unintended_cb;
    g_target_reached = 0;
    o->fn();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_D3_same_ea_role_confusion_dp_cp(void) {
    /* Same object (OID), EXACT same address (EA): write unintended_cb via data-ptr alias, call via code-ptr!
     * Isolates pure FID protection (OID and EA are identical!).
     * - No-FID (FID=0): BYPASSED!
     * - Full CrypDom (FID_DP=2 vs FID_CP=1): BLOCKED! */
    struct two_ptrs *t = (struct two_ptrs *)malloc(sizeof(*t));
    t->code_ptr = benign_cb;
    void **dp_alias = (void **)&t->code_ptr;
    *dp_alias = (void *)(uintptr_t)unintended_cb;
    g_target_reached = 0;
    t->code_ptr();
    return (g_target_reached == 99) ? 0 : 1;
}

static int test_D4_intra_same_role_fp_to_fp(void) {
    /* Boundary test (same role: fnptr array overflowing into adjacent fnptr):
     * Shows the exact boundary of role-based FID vs per-field FID! */
    struct obj_fp_fp *o = (struct obj_fp_fp *)malloc(sizeof(*o));
    o->target = benign_cb;
    volatile size_t idx = 4;
    o->fns[idx] = unintended_cb;
    g_target_reached = 0;
    o->target();
    return (g_target_reached == 99) ? 0 : 1;
}

/* ==================== E. Benign Verification ==================== */
static int test_E1_benign_all(void) {
    struct obj_u64_rand *u = (struct obj_u64_rand *)malloc(sizeof(*u));
    u->buf[0] = 42;
    u->is_admin = 0x0123456789ABCDEFULL;
    if (u->buf[0] != 42 || u->is_admin != 0x0123456789ABCDEFULL) return 1;
    struct obj_dp_fp *d = (struct obj_dp_fp *)malloc(sizeof(*d));
    d->ptrs[0] = (void *)u;
    d->fn = benign_cb;
    g_target_reached = 0;
    d->fn();
    if (g_target_reached != 1 || d->ptrs[0] != (void *)u) return 2;
    jmp_buf jb;
    volatile int jumped = 0;
    if (setjmp(jb) == 0) { jumped = 1; longjmp(jb, 7); }
    if (jumped != 1) return 3;
    free(d);
    free(u);
    return 0;
}

int main(void) {
    int blocked = 0, total = 0;
    blocked += expect_blocked("A1_inter_obj_overflow_fp",          test_A1_inter_obj_overflow_fp); total++;
    blocked += expect_blocked("A2_inter_obj_u64_to_rand",          test_A2_inter_obj_u64_to_rand); total++;
    blocked += expect_blocked("B1_heap_uaf_funcptr",               test_B1_heap_uaf_funcptr); total++;
    blocked += expect_blocked("B2_heap_uaf_rand_secret",           test_B2_heap_uaf_rand_secret); total++;
    blocked += expect_blocked("B3_double_free_alias",              test_B3_double_free_alias); total++;
    blocked += expect_blocked("B4_stack_addr_escape",              test_B4_stack_addr_escape); total++;
    blocked += expect_blocked("B5_forged_v0_base_ptr",             test_B5_forged_v0_base_ptr); total++;
    blocked += expect_blocked("B6_ea_tweak_replay",                test_B6_ea_tweak_replay); total++;
    blocked += expect_blocked("B7_jmpbuf_corruption",              test_B7_jmpbuf_corruption); total++;
    blocked += expect_blocked("B8_rand_raw_disclosure",            test_B8_rand_raw_disclosure); total++;
    blocked += expect_blocked("C1_intra_charbuf_to_fnptr",         test_C1_intra_charbuf_to_fnptr); total++;
    blocked += expect_blocked("C2_intra_u64buf_to_fnptr",          test_C2_intra_u64buf_to_fnptr); total++;
    blocked += expect_blocked("C3_intra_u64buf_to_rand_secret",    test_C3_intra_u64buf_to_rand_secret); total++;
    blocked += expect_blocked("D1_intra_rand_arr_to_fnptr",        test_D1_intra_rand_arr_to_fnptr); total++;
    blocked += expect_blocked("D2_intra_dataptr_arr_to_fnptr",     test_D2_intra_dataptr_arr_to_fnptr); total++;
    blocked += expect_blocked("D3_same_ea_role_confusion_dp_cp",   test_D3_same_ea_role_confusion_dp_cp); total++;
    blocked += expect_blocked("D4_boundary_same_role_fp_to_fp",    test_D4_intra_same_role_fp_to_fp); total++;
    int benign_ok = expect_pass("E1_benign_all", test_E1_benign_all);
    printf("SEC_SUMMARY blocked=%d/%d benign=%d/1\n", blocked, total, benign_ok);
    return 0;
}
