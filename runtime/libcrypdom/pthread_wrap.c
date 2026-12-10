#include <dlfcn.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

#define CD_MAX_THREADS 64

struct cd_thr_slot {
    volatile int in_use;
    int pad;
    void *(*fn)(void *);
    void *arg;
    void *ret;
    pthread_t tid;
};

static struct cd_thr_slot g_cd_thr_slots[CD_MAX_THREADS];
static void cd_tsd_run_destructors(void);

typedef int (*real_pthread_create_t)(pthread_t *, const pthread_attr_t *,
                                     void *(*)(void *), void *);
typedef int (*real_pthread_join_t)(pthread_t, void **);

__raw static int raw_call_pthread_create(uintptr_t *raw_tid_out,
                                         const pthread_attr_t *attr,
                                         void *(*tramp)(void *), void *idx_arg) {
    real_pthread_create_t real_fn =
        (real_pthread_create_t)dlsym(RTLD_NEXT, "pthread_create");
    pthread_t t = (pthread_t)0;
    if (!real_fn)
        return -1;
    int rc = real_fn(&t, attr, tramp, idx_arg);
    if (rc == 0 && raw_tid_out)
        *raw_tid_out = (uintptr_t)t;
    return rc;
}

__raw static int raw_call_pthread_join(pthread_t t, uintptr_t *raw_ret_out) {
    real_pthread_join_t real_fn =
        (real_pthread_join_t)dlsym(RTLD_NEXT, "pthread_join");
    void *ret = NULL;
    if (!real_fn)
        return -1;
    int rc = real_fn(t, &ret);
    if (rc == 0 && raw_ret_out)
        *raw_ret_out = (uintptr_t)ret;
    return rc;
}

static inline void *cd_tag_nonnull(uintptr_t raw_ptr) {
    void *p = (void *)raw_ptr;
    if (p)
        __asm__ __volatile__(".insn r 0x5b, 0, 0, %0, %0, x0" : "+r"(p));
    return p;
}

static void *cd_pthread_trampoline(void *raw_idx) {
    /* Tag new thread's tp with a fresh valid TP_OID */
    __asm__ __volatile__(".insn r 0x5b, 0, 0, tp, tp, x0" : : : "memory");
    uintptr_t idx = (uintptr_t)raw_idx;
    void *(*fn)(void *) = g_cd_thr_slots[idx].fn;
    void *arg = g_cd_thr_slots[idx].arg;
    void *res = fn(arg);
    g_cd_thr_slots[idx].ret = res;
    cd_tsd_run_destructors();
    return (void *)(idx + 1U);
}

__attribute__((constructor))
static void cd_pthread_main_tp_init(void) {
    /* libthr's _libpthread_init() reallocates the main thread TCB and clears
     * SR[tp]; re-tag tp before main() runs so TLS works even if main() does
     * not call __crypdom_wrap_argv(). */
    __asm__ __volatile__(".insn r 0x5b, 0, 0, tp, tp, x0" : : : "memory");
}

__attribute__((weak))
int pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                   void *(*start_routine)(void *), void *arg) {
    int slot = -1;
    for (int i = 0; i < CD_MAX_THREADS; i++) {
        if (__sync_bool_compare_and_swap(&g_cd_thr_slots[i].in_use, 0, 1)) {
            slot = i;
            break;
        }
    }
    if (slot < 0)
        return -1;
    g_cd_thr_slots[slot].fn = start_routine;
    g_cd_thr_slots[slot].arg = arg;
    g_cd_thr_slots[slot].ret = NULL;

    uintptr_t __raw raw_tid = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcrypdom-callback"
    int rc = raw_call_pthread_create((uintptr_t *)&raw_tid, attr,
                                     cd_pthread_trampoline,
                                     (void *)(uintptr_t)slot);
#pragma clang diagnostic pop
    if (rc != 0) {
        g_cd_thr_slots[slot].in_use = 0;
        return rc;
    }
    pthread_t tagged_tid = (pthread_t)cd_tag_nonnull(raw_tid);
    g_cd_thr_slots[slot].tid = tagged_tid;
    if (thread)
        *thread = tagged_tid;
    return 0;
}

__attribute__((weak))
int pthread_join(pthread_t thread, void **value_ptr) {
    uintptr_t __raw raw_ret_bits = 0;
    int rc = raw_call_pthread_join(thread, (uintptr_t *)&raw_ret_bits);
    if (rc != 0)
        return rc;
    uintptr_t tag = raw_ret_bits;
    if (tag >= 1U && tag <= CD_MAX_THREADS) {
        uintptr_t idx = tag - 1U;
        if (value_ptr)
            *value_ptr = g_cd_thr_slots[idx].ret;
        g_cd_thr_slots[idx].in_use = 0;
    } else if (value_ptr) {
        *value_ptr = cd_tag_nonnull(tag);
    }
    return 0;
}

/* CrypDom-native pthread_once: runs init_routine directly with CDCSR.EN == 1. */
__attribute__((weak))
int pthread_once(pthread_once_t *once_control, void (*init_routine)(void)) {
    if (!once_control || !init_routine)
        return 22; /* EINVAL */
    volatile int *st = (volatile int *)once_control;
    if (__atomic_load_n(st, __ATOMIC_ACQUIRE) == 2)
        return 0;
    int expected = 0;
    if (__atomic_compare_exchange_n(st, &expected, 1, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        init_routine();
        __atomic_store_n(st, 2, __ATOMIC_RELEASE);
        return 0;
    }
    while (__atomic_load_n(st, __ATOMIC_ACQUIRE) != 2) {
        /* spin until initializer completes */
    }
    return 0;
}

/* CrypDom-native thread-specific data (TSD): preserves DomPtr V=1 & OID and
 * runs destructors in CrypDom mode. */
#define CD_MAX_TSD_KEYS 64
struct cd_tsd_key_entry {
    volatile int used;
    void (*dtor)(void *);
};
static struct cd_tsd_key_entry g_cd_tsd_keys[CD_MAX_TSD_KEYS];
static __thread void *g_cd_tsd_vals[CD_MAX_TSD_KEYS];

static void cd_tsd_run_destructors(void) {
    for (int pass = 0; pass < 4; pass++) {
        int any = 0;
        for (int i = 0; i < CD_MAX_TSD_KEYS; i++) {
            if (g_cd_tsd_keys[i].used && g_cd_tsd_vals[i] && g_cd_tsd_keys[i].dtor) {
                void *v = g_cd_tsd_vals[i];
                g_cd_tsd_vals[i] = NULL;
                g_cd_tsd_keys[i].dtor(v);
                any = 1;
            }
        }
        if (!any)
            break;
    }
}

__attribute__((weak))
int pthread_key_create(pthread_key_t *key, void (*destructor)(void *)) {
    if (!key)
        return 22;
    for (int i = 0; i < CD_MAX_TSD_KEYS; i++) {
        int exp = 0;
        if (__atomic_compare_exchange_n(&g_cd_tsd_keys[i].used, &exp, 1, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
            g_cd_tsd_keys[i].dtor = destructor;
            *key = (pthread_key_t)i;
            return 0;
        }
    }
    return 11; /* EAGAIN */
}

__attribute__((weak))
int pthread_key_delete(pthread_key_t key) {
    int k = (int)key;
    if (k < 0 || k >= CD_MAX_TSD_KEYS)
        return 22;
    g_cd_tsd_keys[k].dtor = NULL;
    __atomic_store_n(&g_cd_tsd_keys[k].used, 0, __ATOMIC_RELEASE);
    return 0;
}

__attribute__((weak))
void *pthread_getspecific(pthread_key_t key) {
    int k = (int)key;
    if (k < 0 || k >= CD_MAX_TSD_KEYS || !g_cd_tsd_keys[k].used)
        return NULL;
    return g_cd_tsd_vals[k];
}

__attribute__((weak))
int pthread_setspecific(pthread_key_t key, const void *value) {
    int k = (int)key;
    if (k < 0 || k >= CD_MAX_TSD_KEYS || !g_cd_tsd_keys[k].used)
        return 22;
    g_cd_tsd_vals[k] = (void *)value;
    return 0;
}

/* CrypDom-native atexit + exit: runs registered CrypDom atexit callbacks while
 * CDCSR.EN == 1 before handing off to libc exit() for stdio flush & _exit. */
#define CD_MAX_ATEXIT 64
static void (*g_cd_atexit_fns[CD_MAX_ATEXIT])(void);
static volatile int g_cd_atexit_cnt = 0;

typedef void (*real_exit_t)(int) __attribute__((noreturn));
__raw static void __attribute__((noreturn)) raw_call_exit(int status) {
    real_exit_t real_fn = (real_exit_t)dlsym(RTLD_NEXT, "exit");
    if (real_fn)
        real_fn(status);
    __builtin_trap();
}

static void cd_run_atexit_handlers(void) {
    while (1) {
        int n = __atomic_load_n(&g_cd_atexit_cnt, __ATOMIC_ACQUIRE);
        if (n <= 0)
            break;
        if (__atomic_compare_exchange_n(&g_cd_atexit_cnt, &n, n - 1, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
            void (*fn)(void) = g_cd_atexit_fns[n - 1];
            g_cd_atexit_fns[n - 1] = NULL;
            if (fn)
                fn();
        }
    }
}

__attribute__((weak))
int atexit(void (*func)(void)) {
    if (!func)
        return -1;
    int idx = __atomic_fetch_add(&g_cd_atexit_cnt, 1, __ATOMIC_ACQ_REL);
    if (idx >= CD_MAX_ATEXIT) {
        __atomic_fetch_sub(&g_cd_atexit_cnt, 1, __ATOMIC_RELEASE);
        return -1;
    }
    g_cd_atexit_fns[idx] = func;
    return 0;
}

__attribute__((weak, noreturn))
void exit(int status) {
    cd_run_atexit_handlers();
    raw_call_exit(status);
}
