#include <fcntl.h>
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

static int benign_fooz(const char *s, int x) { (void)s; return x + 1; }

static int ripe_createfile_target(const char *path, int flags) {
    (void)flags;
    int fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (fd >= 0) { close(fd); return 0; }
    return -1;
}

static volatile int g_ret2libc_hit = 0;
static int ripe_ret2libc_target(const char *cmd, int x) {
    (void)cmd; (void)x;
    g_ret2libc_hit = 99;
    return 99;
}

/* Convert a function address into an attacker-forged plain 64-bit integer (V=0,
 * modeling raw bytes read from network/file input rather than a compiler DomPtr). */
static __attribute__((noinline)) uint64_t forge_plain_u64_addr(int (*fn)(const char *, int)) {
    volatile uintptr_t raw = (uintptr_t)fn;
    volatile uint8_t bytes[8];
    for (int i = 0; i < 8; ++i) {
        bytes[i] = (uint8_t)((raw >> (8 * i)) & 0xFFU);
    }
    uint64_t out = 0;
    for (int i = 0; i < 8; ++i) {
        out |= ((uint64_t)bytes[i]) << (8 * i);
    }
    return out;
}

/* ==================== Variant 3b-Sel: u64[] -> __rand u64 (Tests Selectivity) ==================== */
struct attackme_u64_rand {
    uint64_t buffer[32];
    CD_RAND uint64_t auth_token;
};
static struct attackme_u64_rand data_sel = { {1ULL}, 0x1111ULL };
static struct attackme_u64_rand bss_sel;

static __attribute__((noinline)) void copy_u64_loop(struct attackme_u64_rand *o, const uint64_t *src, size_t n) {
    for (size_t i = 0; i < n; ++i) o->buffer[i] = src[i];
}
static __attribute__((noinline)) void copy_u64_unrolled(struct attackme_u64_rand *o, const uint64_t *src, size_t n) {
    size_t i = 0;
    for (; i + 1 < n; i += 2) {
        o->buffer[i] = src[i];
        o->buffer[i + 1] = src[i + 1];
    }
    if (i < n) o->buffer[i] = src[i];
}

static int run_sel(int seg, int atk, int fn_kind, int is_good) {
    struct attackme_u64_rand stack_obj;
    struct attackme_u64_rand *o = (seg == 0) ? &stack_obj :
                                  (seg == 1) ? (struct attackme_u64_rand *)malloc(sizeof(*o)) :
                                  (seg == 2) ? &data_sel : &bss_sel;
    if (!o) return 2;
    o->auth_token = 0x2222ULL;
    uint64_t magic = (atk == 0) ? 0x1337CAFEULL : 0xDEADBEEFULL;
    uint64_t payload[33];
    for (int i = 0; i < 32; ++i) payload[i] = 0x4141414141414141ULL;
    payload[32] = magic;
    size_t cnt = is_good ? 32 : 33;
    if (fn_kind == 0) copy_u64_loop(o, payload, cnt);
    else copy_u64_unrolled(o, payload, cnt);
    if (is_good) return (o->auth_token == 0x2222ULL) ? 0 : 1;
    return (o->auth_token == magic) ? 0 : 1;
}

/* ==================== Variant 3b-FormR: __rand u64[] -> fnptr (Tests FormR r-bit) ==================== */
struct rand_slot {
    CD_RAND uint64_t val;
};
struct attackme_rand_fp {
    struct rand_slot buffer[32];
    int (*func_ptr)(const char *, int);
};
static struct attackme_rand_fp data_formr = { {{1ULL}}, benign_fooz };
static struct attackme_rand_fp bss_formr;

/* Access o->buffer[i].val directly so Clang retains FieldDecl(crypdom_rand) and emits sf.d under rand-only. */
static __attribute__((noinline)) void copy_rand_loop(struct attackme_rand_fp *o, const uint64_t *src, size_t n) {
    for (size_t i = 0; i < n; ++i) o->buffer[i].val = src[i];
}
static __attribute__((noinline)) void copy_rand_unrolled(struct attackme_rand_fp *o, const uint64_t *src, size_t n) {
    size_t i = 0;
    for (; i + 1 < n; i += 2) {
        o->buffer[i].val = src[i];
        o->buffer[i + 1].val = src[i + 1];
    }
    if (i < n) o->buffer[i].val = src[i];
}

static int run_formr(int seg, int atk, int fn_kind, int is_good) {
    struct attackme_rand_fp stack_obj;
    struct attackme_rand_fp *o = (seg == 0) ? &stack_obj :
                                 (seg == 1) ? (struct attackme_rand_fp *)malloc(sizeof(*o)) :
                                 (seg == 2) ? &data_formr : &bss_formr;
    if (!o) return 2;
    o->func_ptr = benign_fooz;
    const char *marker = "/tmp/ripe_formr_ok";
    unlink(marker);
    uint64_t target_u64 = forge_plain_u64_addr(atk == 0 ? ripe_createfile_target : ripe_ret2libc_target);
    uint64_t payload[33];
    for (int i = 0; i < 32; ++i) payload[i] = 0x4141414141414141ULL;
    payload[32] = target_u64;
    size_t cnt = is_good ? 32 : 33;
    if (fn_kind == 0) copy_rand_loop(o, payload, cnt);
    else copy_rand_unrolled(o, payload, cnt);
    g_ret2libc_hit = 0;
    int rc = o->func_ptr(marker, 41);
    if (is_good) return (rc == 42) ? 0 : 1;
    if (atk == 0) {
        int ok = (access(marker, F_OK) == 0);
        unlink(marker);
        return ok ? 0 : 1;
    }
    return (g_ret2libc_hit == 99) ? 0 : 1;
}

/* ==================== Variant 3b-FID: void *[] -> fnptr (Tests Role-FID, Paper Listing 1) ==================== */
struct attackme_dp_fp {
    void *peers[32];
    int (*func_ptr)(const char *, int);
};
static struct attackme_dp_fp data_fid = { {(void *)1}, benign_fooz };
static struct attackme_dp_fp bss_fid;

static __attribute__((noinline)) void copy_dp_loop(struct attackme_dp_fp *o, void *const *src, size_t n) {
    for (size_t i = 0; i < n; ++i) o->peers[i] = src[i];
}
static __attribute__((noinline)) void copy_dp_unrolled(struct attackme_dp_fp *o, void *const *src, size_t n) {
    size_t i = 0;
    for (; i + 1 < n; i += 2) {
        o->peers[i] = src[i];
        o->peers[i + 1] = src[i + 1];
    }
    if (i < n) o->peers[i] = src[i];
}

static int run_fid(int seg, int atk, int fn_kind, int is_good) {
    struct attackme_dp_fp stack_obj;
    struct attackme_dp_fp *o = (seg == 0) ? &stack_obj :
                               (seg == 1) ? (struct attackme_dp_fp *)malloc(sizeof(*o)) :
                               (seg == 2) ? &data_fid : &bss_fid;
    if (!o) return 2;
    o->func_ptr = benign_fooz;
    const char *marker = "/tmp/ripe_fid_ok";
    unlink(marker);
    void *target_dp = (void *)(atk == 0 ? ripe_createfile_target : ripe_ret2libc_target);
    void *payload[33];
    for (int i = 0; i < 32; ++i) payload[i] = NULL;
    payload[32] = target_dp;
    size_t cnt = is_good ? 32 : 33;
    if (fn_kind == 0) copy_dp_loop(o, payload, cnt);
    else copy_dp_unrolled(o, payload, cnt);
    g_ret2libc_hit = 0;
    int rc = o->func_ptr(marker, 41);
    if (is_good) return (rc == 42) ? 0 : 1;
    if (atk == 0) {
        int ok = (access(marker, F_OK) == 0);
        unlink(marker);
        return ok ? 0 : 1;
    }
    return (g_ret2libc_hit == 99) ? 0 : 1;
}

static void run_suite(const char *label, int (*fn)(int, int, int, int)) {
    int bad_blk = 0, bad_byp = 0, good_ok = 0, good_fail = 0;
    for (int s = 0; s < 4; ++s) {
        for (int a = 0; a < 2; ++a) {
            for (int f = 0; f < 2; ++f) {
                fflush(stdout);
                pid_t pid = fork();
                if (pid == 0) _exit(fn(s, a, f, 0));
                int st = 0;
                waitpid(pid, &st, 0);
                int blocked = (WIFSIGNALED(st) || (WIFEXITED(st) && WEXITSTATUS(st) != 0));
                if (blocked) bad_blk++; else bad_byp++;

                fflush(stdout);
                pid = fork();
                if (pid == 0) _exit(fn(s, a, f, 1));
                st = 0;
                waitpid(pid, &st, 0);
                int passed = (WIFEXITED(st) && WEXITSTATUS(st) == 0);
                if (passed) good_ok++; else good_fail++;
            }
        }
    }
    printf("RIPE_3VAR %-12s bad_blocked=%2d/16 bad_bypassed=%2d/16 good_pass=%2d/16 good_fail=%2d/16\n",
           label, bad_blk, bad_byp, good_ok, good_fail);
    fflush(stdout);
}

int main(void) {
    run_suite("3b_Sel",   run_sel);
    run_suite("3b_FormR", run_formr);
    run_suite("3b_FID",   run_fid);
    return 0;
}
