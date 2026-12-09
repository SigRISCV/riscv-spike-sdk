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
