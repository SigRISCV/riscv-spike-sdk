#include "m8_e2e.h"
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int g_pass = 0;
static int g_fail = 0;

#define CHECK(cond, name) do { \
    if (cond) { g_pass++; } \
    else { fprintf(stderr, "FAIL [%s]: %s (line %d)\n", name, #cond, __LINE__); g_fail++; } \
} while (0)

/* ---- __raw helpers for callbacks & security red-team tests ---- */
__raw static int raw_cb_fn(int a, int b) {
    return a * 10 + b;
}

__raw static void raw_corrupt_qword(void *p) {
    volatile uint64_t *q = (volatile uint64_t *)p;
    *q ^= 0x1ULL;
}

__raw static void raw_copy_qword(void *dst, const void *src) {
    *(volatile uint64_t *)dst = *(const volatile uint64_t *)src;
}

/* ---- T1: Multi-TU globals, static, .rodata, TLS ---- */
static void test_t1_globals(void) {
    CHECK(tu2_check_globals() == 0, "T1_tu2_globals");
    CHECK(g_shared_rec.val_ptr == &g_shared_val, "T1_cross_tu_ptr_eq");
    CHECK(*g_shared_rec.val_ptr == 1234, "T1_cross_tu_deref");
    CHECK(g_shared_rec.fn(20, 22) == 42, "T1_cross_tu_fnptr");
    CHECK(g_shared_rec.secret_u64 == 0xfeedfacecafebeefULL, "T1_cross_tu_rand_u64");
    CHECK(g_shared_rec.secret_f64 == 2.5, "T1_cross_tu_rand_f64");
    CHECK(g_shared_null_ptr == NULL, "T1_null_global");
    CHECK(g_ro_ops[1](6, 7) == 42, "T1_rodata_fnptr");
    CHECK(g_tls_shared_ptr != NULL && *g_tls_shared_ptr == 40, "T1_tls_ptr");
}

/* ---- T2: Pointers, ptr-to-ptr, ptr arithmetic, NULL, ternary ---- */
static void test_t2_pointers(void) {
    int vals[4] = {11, 22, 33, 44};
    int *p1 = &vals[1];
    int **p2 = &p1;
    int ***p3 = &p2;
    CHECK(***p3 == 22, "T2_triple_ptr");
    int *q = p1 + 2;
    CHECK(*q == 44, "T2_ptr_add");
    ptrdiff_t diff = q - &vals[0];
    CHECK(diff == 3, "T2_ptr_diff");
    int *maybe = (diff == 3) ? q : NULL;
    int *maybe_null = (diff == 99) ? q : NULL;
    CHECK(maybe != NULL && *maybe == 44, "T2_ternary_nonnull");
    CHECK(maybe_null == NULL, "T2_ternary_null");
}

/* ---- T3 & T4: Struct assign, local {0}, memcpy, memmove, memset, calloc ---- */
static void test_t3_t4_agg_memops(void) {
    struct Record z = {0};
    CHECK(z.id == 0 && z.val_ptr == NULL && z.fn == NULL &&
          z.secret_u64 == 0 && z.secret_f64 == 0.0, "T3_local_zero_init");

    struct Record copy = g_shared_rec;
    CHECK(copy.id == 42 && *copy.val_ptr == 1234 && copy.fn(3, 4) == 7 &&
          copy.secret_u64 == 0xfeedfacecafebeefULL && copy.secret_f64 == 2.5 &&
          strcmp(copy.label, "tu2_rec") == 0, "T3_struct_assign");

    struct Record *arr = (struct Record *)calloc(5, sizeof(struct Record));
    CHECK(arr != NULL, "T4_calloc_nonnull");
    for (int i = 0; i < 5; i++) {
        CHECK(arr[i].val_ptr == NULL && arr[i].fn == NULL && arr[i].secret_u64 == 0,
              "T4_calloc_zero_slots");
    }

    for (int i = 0; i < 4; i++) {
        arr[i].id = i + 1;
        arr[i].val_ptr = &g_shared_arr[i];
        arr[i].fn = g_ro_ops[i % 3];
        arr[i].secret_u64 = 0x1000ULL + (uint64_t)i;
        arr[i].secret_f64 = (double)i + 0.25;
    }

    struct Record dst_arr[4];
    memcpy(dst_arr, arr, 4 * sizeof(struct Record));
    CHECK(*dst_arr[2].val_ptr == 30 && dst_arr[2].fn(10, 3) == 7 &&
          dst_arr[2].secret_u64 == 0x1002ULL && dst_arr[2].secret_f64 == 2.25,
          "T4_typed_memcpy");

    /* Overlapping forward memmove (dst > src -> backward copy!) */
    memmove(&arr[1], &arr[0], 3 * sizeof(struct Record));
    CHECK(arr[1].id == 1 && *arr[1].val_ptr == 10 &&
          arr[2].id == 2 && *arr[2].val_ptr == 20 &&
          arr[3].id == 3 && *arr[3].val_ptr == 30 &&
          arr[3].secret_u64 == 0x1002ULL, "T4_memmove_overlap_bwd");

    /* Overlapping backward memmove (dst < src -> forward copy!) */
    memmove(&arr[0], &arr[1], 3 * sizeof(struct Record));
    CHECK(arr[0].id == 1 && *arr[0].val_ptr == 10 &&
          arr[2].id == 3 && *arr[2].val_ptr == 30 &&
          arr[2].secret_u64 == 0x1002ULL, "T4_memmove_overlap_fwd");

    memset(dst_arr, 0, sizeof(dst_arr));
    CHECK(dst_arr[0].val_ptr == NULL && dst_arr[3].val_ptr == NULL &&
          dst_arr[3].secret_u64 == 0, "T4_typed_memset_zero");

    free(arr);
}

/* ---- T5: Linked list + BST + realloc ---- */
struct ListNode {
    int val;
    int pad;
    struct ListNode *next;
    __rand uint64_t magic;
};

static void test_t5_heap_structures(void) {
    struct ListNode *head = NULL;
    for (int i = 0; i < 32; i++) {
        struct ListNode *n = (struct ListNode *)malloc(sizeof(struct ListNode));
        n->val = i;
        n->next = head;
        n->magic = 0xabcd0000ULL ^ (uint64_t)i;
        head = n;
    }
    int sum = 0;
    int ok = 1;
    struct ListNode *cur = head;
    for (int i = 31; i >= 0; i--) {
        if (!cur || cur->val != i || cur->magic != (0xabcd0000ULL ^ (uint64_t)i)) {
            ok = 0;
            break;
        }
        sum += cur->val;
        struct ListNode *nx = cur->next;
        free(cur);
        cur = nx;
    }
    CHECK(ok && cur == NULL && sum == 496, "T5_linked_list");

    int *buf = (int *)malloc(4 * sizeof(int));
    for (int i = 0; i < 4; i++) buf[i] = i * 7;
    buf = (int *)realloc(buf, 64 * sizeof(int));
    buf[63] = 999;
    CHECK(buf[0] == 0 && buf[3] == 21 && buf[63] == 999, "T5_realloc");
    free(buf);
}

/* ---- T6: Deep recursion, leaf fn, large stack frame (>4KB), VLA, aligned(64) ---- */
__attribute__((noinline))
static int leaf_add(int a, int b) {
    return a + b;
}

__attribute__((noinline))
static int deep_recurse(int depth, int *acc) {
    int local = depth;
    int *p = &local;
    if (depth == 0)
        return *acc;
    *acc += *p;
    return deep_recurse(depth - 1, acc);
}

__attribute__((noinline))
static int large_frame_test(int seed) {
    volatile char big[4096];
    int *p = &g_shared_val;
    __rand uint64_t secret = 0x55aa55aa55aa55aaULL ^ (uint64_t)seed;
    big[0] = (char)seed;
    big[4095] = (char)(seed + 1);
    int r = tu2_add(*p, (int)(big[0] + big[4095]));
    return (secret == (0x55aa55aa55aa55aaULL ^ (uint64_t)seed)) ? r : -1;
}

__attribute__((noinline))
static int vla_and_align_test(int n) {
    int vla[n];
    __attribute__((aligned(64))) int aligned_arr[8];
    int *p = &aligned_arr[0];
    for (int i = 0; i < n; i++) vla[i] = i + 1;
    for (int i = 0; i < 8; i++) aligned_arr[i] = i * 2;
    int s = 0;
    for (int i = 0; i < n; i++) s += vla[i];
    return s + p[7] + (((uintptr_t)p & 63U) == 0 ? 1000 : -9999);
}

static void test_t6_frames(void) {
    CHECK(leaf_add(19, 23) == 42, "T6_leaf");
    int acc = 0;
    int res = deep_recurse(80, &acc);
    CHECK(res == 3240 && acc == 3240, "T6_deep_recursion_80");
    CHECK(large_frame_test(5) == 1234 + 11, "T6_large_frame_4KB");
    CHECK(vla_and_align_test(10) == 55 + 14 + 1000, "T6_vla_and_align64");
}

/* ---- T7: Heavy register pressure forcing DomPtr & RandData spills ---- */
__attribute__((noinline))
static int clobber_all_temps(int x) {
    volatile int y = x * 3 + 1;
    return y;
}

__attribute__((noinline))
static uint64_t spill_stress_test(int *base) {
    /* Keep 18 distinct pointers + 6 __rand secrets live across multiple calls! */
    int *p0  = base + 0, *p1  = base + 1, *p2  = base + 2, *p3  = base + 3;
    int *p4  = base + 4, *p5  = base + 5, *p6  = base + 6, *p7  = base + 7;
    int a0 = 1, a1 = 2, a2 = 3, a3 = 4, a4 = 5, a5 = 6, a6 = 7, a7 = 8;
    int *q0 = &a0, *q1 = &a1, *q2 = &a2, *q3 = &a3;
    int *q4 = &a4, *q5 = &a5, *q6 = &a6, *q7 = &a7;

    struct {
        __rand uint64_t r0, r1, r2, r3, r4, r5;
    } sec = { 0x111ULL, 0x222ULL, 0x333ULL, 0x444ULL, 0x555ULL, 0x666ULL };
    uint64_t v0 = sec.r0, v1 = sec.r1, v2 = sec.r2;
    uint64_t v3 = sec.r3, v4 = sec.r4, v5 = sec.r5;

    int c1 = clobber_all_temps(*p0 + *q0);
    int c2 = clobber_all_temps(c1 + *p1 + *q1);

    uint64_t sum = (uint64_t)(c1 + c2);
    sum += (uint64_t)(*p0 + *p1 + *p2 + *p3 + *p4 + *p5 + *p6 + *p7);
    sum += (uint64_t)(*q0 + *q1 + *q2 + *q3 + *q4 + *q5 + *q6 + *q7);
    sum += v0 + v1 + v2 + v3 + v4 + v5;
    return sum;
}

static void test_t7_spills(void) {
    /* Expected: p0..p7 sum = 360, q0..q7 sum = 36,
     * c1 = (10+1)*3+1 = 34, c2 = (34+20+2)*3+1 = 169,
     * v0..v5 = 0x111+0x222+0x333+0x444+0x555+0x666 = 0x1665 = 5733.
     * Total = 34 + 169 + 360 + 36 + 5733 = 6332 */
    uint64_t got = spill_stress_test(g_shared_arr);
    CHECK(got == 6332ULL, "T7_spill_stress_24live");
}

/* ---- T8: Function pointers + __raw direct/indirect callbacks ---- */
static void test_t8_fnptrs_and_raw(void) {
    op_fn_t fp = tu2_mul;
    CHECK(fp(7, 8) == 56, "T8_indirect_crypdom_fn");
    CHECK(raw_cb_fn(4, 2) == 42, "T8_direct_raw_fn");
    int (* __raw rfp)(int, int) = raw_cb_fn;
    CHECK(rfp(5, 9) == 59, "T8_indirect_raw_fn");
}

/* ---- T9: External libc via SWITCHS (snprintf, strchr, strstr, fopen, getenv) ---- */
static void test_t9_libc_switchs(void) {
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "crypdom:%d:%s", 2026, "ok");
    CHECK(n == 15 && strcmp(buf, "crypdom:2026:ok") == 0, "T9_snprintf");

    char *colon = strchr(buf, ':');
    CHECK(colon != NULL && strcmp(colon, ":2026:ok") == 0, "T9_strchr_retag");
    /* Store strchr result into a CrypDom pointer slot (tests OID re-attachment!) */
    struct { char *tok; } holder;
    holder.tok = colon;
    CHECK(holder.tok[1] == '2', "T9_strchr_stored_sfc");

    char *sub = strstr(buf, "2026");
    CHECK(sub != NULL && sub[0] == '2', "T9_strstr_retag");

    /* fopen/fprintf/fgets/fclose (tests external raw ptr return SETOID!) */
    FILE *f = fopen("/tmp/m8_test_io.txt", "w+");
    CHECK(f != NULL, "T9_fopen");
    if (f) {
        fprintf(f, "hello_crypdom_42\n");
        rewind(f);
        char line[64] = {0};
        char *got = fgets(line, sizeof(line), f);
        CHECK(got == line && strncmp(line, "hello_crypdom_42", 16) == 0, "T9_fgets");
        fclose(f);
        unlink("/tmp/m8_test_io.txt");
    }

    char *path_env = getenv("PATH");
    CHECK(path_env != NULL && strlen(path_env) > 0, "T9_getenv");
}

/* ---- T10: argc/argv/envp + getopt ---- */
static void test_t10_argv_getopt(int argc, char **argv, char **envp) {
    CHECK(argc >= 4, "T10_argc");
    CHECK(argv != NULL && argv[0] != NULL && strlen(argv[0]) > 0, "T10_argv0");
    CHECK(envp != NULL && envp[0] != NULL, "T10_envp0");
    int got_a = 0;
    const char *got_b = NULL;
    int ch;
    optind = 1;
    optreset = 1;
    while ((ch = getopt(argc, argv, "ab:")) != -1) {
        if (ch == 'a') got_a = 1;
        else if (ch == 'b') got_b = optarg;
    }
    CHECK(got_a == 1 && got_b != NULL && strcmp(got_b, "hello") == 0, "T10_getopt");
}

/* ---- T11: libcrypdom qsort & bsearch with CrypDom callbacks ---- */
struct SortItem {
    int key;
    int val;
};

static int cmp_item(const void *a, const void *b) {
    const struct SortItem *ia = (const struct SortItem *)a;
    const struct SortItem *ib = (const struct SortItem *)b;
    return (ia->key > ib->key) - (ia->key < ib->key);
}

static void test_t11_qsort_bsearch(void) {
    struct SortItem items[6] = {
        {42, 1}, {7, 2}, {99, 3}, {1, 4}, {50, 5}, {13, 6}
    };
    qsort(items, 6, sizeof(struct SortItem), cmp_item);
    CHECK(items[0].key == 1 && items[1].key == 7 && items[2].key == 13 &&
          items[3].key == 42 && items[4].key == 50 && items[5].key == 99,
          "T11_qsort");

    struct SortItem needle = {42, 0};
    struct SortItem *found = (struct SortItem *)bsearch(
        &needle, items, 6, sizeof(struct SortItem), cmp_item);
    CHECK(found != NULL && found->key == 42 && found->val == 1, "T11_bsearch");
}

/* ---- T12: signal + fork + pthread ---- */
static volatile sig_atomic_t g_sig_count = 0;

static void sig_handler(int signo) {
    if (signo == SIGUSR1) {
        int *p = &g_shared_val;
        if (*p == 1234)
            g_sig_count++;
    }
}

struct ThreadArg {
    int *target;
    int delta;
    int result;
};

static void *thread_worker(void *arg) {
    struct ThreadArg *ta = (struct ThreadArg *)arg;
    g_tls_shared_ptr = ta->target;
    ta->result = *g_tls_shared_ptr + ta->delta;
    return ta;
}

static void test_t12_sig_fork_pthread(void) {
    signal(SIGUSR1, sig_handler);
    raise(SIGUSR1);
    CHECK(g_sig_count == 1, "T12_signal_handler");

    pid_t pid = fork();
    if (pid == 0) {
        /* Child verifies CrypDom works cleanly post-fork with reseeded PRNG */
        int *p = (int *)malloc(sizeof(int));
        *p = 77;
        int ok = (*p == 77 && *g_shared_rec.val_ptr == 1234);
        free(p);
        _exit(ok ? 0 : 1);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    CHECK(WIFEXITED(st) && WEXITSTATUS(st) == 0, "T12_fork_child");

    pthread_t th;
    struct ThreadArg ta = { .target = &g_shared_val, .delta = 66, .result = 0 };
    int rc = pthread_create(&th, NULL, thread_worker, &ta);
    void *ret = NULL;
    if (rc == 0)
        pthread_join(th, &ret);
    CHECK(rc == 0 && ret == &ta && ta.result == 1300, "T12_pthread");
}

/* ---- T13: Security negative checks (tampering MUST trigger SIGSEGV) ---- */
struct Box {
    int *ptr;
};

static int expect_segv(void (*attack)(void)) {
    pid_t pid = fork();
    if (pid == 0) {
        attack();
        _exit(0); /* Failed to fault! */
    }
    int st = 0;
    waitpid(pid, &st, 0);
    return WIFSIGNALED(st) && (WTERMSIG(st) == SIGSEGV || WTERMSIG(st) == SIGBUS);
}

static void attack_corrupt_ptr(void) {
    struct Box *b = (struct Box *)malloc(sizeof(struct Box));
    b->ptr = &g_shared_val;
    raw_corrupt_qword(&b->ptr);
    volatile int x = *b->ptr;
    (void)x;
}

static void attack_cross_domain_transplant(void) {
    struct Box *a = (struct Box *)malloc(sizeof(struct Box));
    struct Box *b = (struct Box *)malloc(sizeof(struct Box));
    a->ptr = &g_shared_val;
    b->ptr = NULL;
    /* Copy raw ciphertext from domain A into domain B -> wrong OID & VA! */
    raw_copy_qword(&b->ptr, &a->ptr);
    volatile int x = *b->ptr;
    (void)x;
}

static void test_t13_security(void) {
    CHECK(expect_segv(attack_corrupt_ptr), "T13a_corrupt_ptr_fault");
    CHECK(expect_segv(attack_cross_domain_transplant), "T13b_cross_domain_transplant_fault");
}

int main(int argc, char **argv, char **envp) {
    test_t1_globals();
    test_t2_pointers();
    test_t3_t4_agg_memops();
    test_t5_heap_structures();
    test_t6_frames();
    test_t7_spills();
    test_t8_fnptrs_and_raw();
    test_t9_libc_switchs();
    test_t10_argv_getopt(argc, argv, envp);
    test_t11_qsort_bsearch();
    test_t12_sig_fork_pthread();
    test_t13_security();

    printf("M8_E2E[%s]: pass=%d fail=%d\n", argv[0], g_pass, g_fail);
    return g_fail == 0 ? 0 : 1;
}
