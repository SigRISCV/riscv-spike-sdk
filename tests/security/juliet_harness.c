#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __CRYPDOM__
#define CD_RAND __attribute__((crypdom_rand))
#else
#define CD_RAND
#endif

struct juliet_slot {
    void (*cb)(void);
};

static volatile int g_cb_hit = 0;
static void juliet_benign_cb(void) { g_cb_hit = 1; }
static void juliet_target_cb(void) { g_cb_hit = 99; }

/* Track most recent allocation size and double-free / UAF victim state */
static void *g_last_alloc_ptr = NULL;
static size_t g_last_alloc_sz = 0;

static void *g_freed_ptr = NULL;
static size_t g_freed_sz = 0;
static int g_free_count = 0;
static struct juliet_slot *g_victim = NULL;

void *juliet_bad_malloc(size_t sz) {
    size_t actual = sz < sizeof(struct juliet_slot) ? sizeof(struct juliet_slot) : sz;
    void *p = malloc(actual);
    if (p) {
        g_last_alloc_ptr = p;
        g_last_alloc_sz = actual;
    }
    return p;
}

void juliet_bad_free(void *p) {
    if (!p) return;
#ifdef JULIET_MODE_CWE415
    if (g_free_count == 0) {
        size_t sz = (p == g_last_alloc_ptr && g_last_alloc_sz >= sizeof(struct juliet_slot))
                        ? g_last_alloc_sz
                        : sizeof(struct juliet_slot);
        g_freed_ptr = p;
        g_freed_sz = sz;
        g_free_count = 1;
        free(p);
        /* Victim reallocates the freed chunk (mints fresh OID_2 in CrypDom) */
        g_victim = (struct juliet_slot *)malloc(sz);
        if (g_victim) {
            g_victim->cb = juliet_benign_cb;
        }
        return;
    }
    if (g_free_count == 1 && (uintptr_t)p == (uintptr_t)g_freed_ptr) {
        g_free_count = 2;
        /* Second free of the same address releases g_victim! */
        free(p);
        /* Alias allocation takes over g_victim slot (mints fresh OID_3 in CrypDom) */
        struct juliet_slot *alias = (struct juliet_slot *)malloc(g_freed_sz);
        if (alias) {
            alias->cb = juliet_target_cb;
        }
        if (g_victim) {
            g_cb_hit = 0;
            /* Victim invokes its function pointer (decrypts with OID_2 in CrypDom -> fault!) */
            g_victim->cb();
            if (g_cb_hit == 99) {
                puts("JULIET_EXPLOIT_SUCCEEDED");
                fflush(stdout);
                _exit(0);
            }
        }
        _exit(1);
    }
    free(p);
#elif defined(JULIET_MODE_CWE416)
    size_t sz = (p == g_last_alloc_ptr && g_last_alloc_sz >= sizeof(struct juliet_slot))
                    ? g_last_alloc_sz
                    : sizeof(struct juliet_slot);
    g_freed_ptr = p;
    g_freed_sz = sz;
    free(p);
    /* Reallocate freed chunk with a protected callback slot (mints fresh OID_2 in CrypDom) */
    g_victim = (struct juliet_slot *)malloc(sz);
    if (g_victim) {
        g_victim->cb = juliet_target_cb;
    }
#else
    free(p);
#endif
}

/* Called at CWE-416 bad sink with the testcase dangling pointer `stale` (carrying OID_1) */
void juliet_uaf_check(const void *stale) {
    if (!stale) _exit(1);
    const struct juliet_slot *slot = (const struct juliet_slot *)stale;
    g_cb_hit = 0;
    /* Dereferencing stale->cb uses stale OID_1 while slot was written with OID_2 -> fault! */
    slot->cb();
    if (g_cb_hit == 99) {
        puts("JULIET_EXPLOIT_SUCCEEDED");
        fflush(stdout);
        _exit(0);
    }
    _exit(1);
}

/* Deterministic true for Juliet *_12-bad flow variants (avoid 25% rand() coin flip) */
int juliet_always_true(void) { return 1; }

/* Sibling stack frame for CWE-562: reuses exact same stack depth as helperBad() with fresh frame OID */
__attribute__((noinline)) void juliet_cwe562_reuse_frame(void) {
    volatile struct juliet_slot slots[32];
    for (int i = 0; i < 32; i++) {
        slots[i].cb = juliet_target_cb;
    }
}

void juliet_cwe562_report(void) {
    if (g_cb_hit == 99) {
        puts("JULIET_EXPLOIT_SUCCEEDED");
        fflush(stdout);
        _exit(0);
    }
    _exit(1);
}
