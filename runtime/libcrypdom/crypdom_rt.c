#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Weak probe: non-null only when libthr (-pthread) is linked, in which case
 * libthr's _libpthread_init() reallocated TCB and cleared SR[tp] to V==0. */
extern int pthread_self(void) __attribute__((weak));

/* Raw libc environ (unencrypted pointer array owned by crt1/libc). */
extern __raw char **environ;

/* CrypDom-protected mirror of environ for CrypDom user code (redirected from
 * extern char **environ by RISCVCrypDomLateLower). */
char **__crypdom_environ = NULL;
static int cd_environ_inited = 0;

static void cd_ensure_tp_oid(void) {
    if (pthread_self != NULL) {
        __asm__ __volatile__(".insn r 0x5b, 0, 0, tp, tp, x0" : : : "memory");
    }
}

__raw static char **cd_read_libc_environ(void) {
    return environ;
}

__raw static char *cd_read_raw_strptr(char * const *arr, size_t idx) {
    return arr[idx];
}

__raw static size_t cd_count_raw_strv(char * const *arr) {
    size_t n = 0;
    if (!arr)
        return 0;
    while (arr[n] != NULL)
        n++;
    return n;
}

char **__crypdom_wrap_envp(char **raw_envp) {
    if (!raw_envp)
        return NULL;
    size_t n = cd_count_raw_strv(raw_envp);
    char **cd_envp = (char **)malloc((n + 1) * sizeof(char *));
    if (!cd_envp)
        return NULL;
    for (size_t i = 0; i < n; i++) {
        char *raw_s = cd_read_raw_strptr(raw_envp, i);
        cd_envp[i] = raw_s ? strdup(raw_s) : NULL;
    }
    cd_envp[n] = NULL;
    return cd_envp;
}

__attribute__((constructor))
static void __crypdom_init_environ(void) {
    cd_ensure_tp_oid();
    if (!cd_environ_inited) {
        cd_environ_inited = 1;
        __crypdom_environ = __crypdom_wrap_envp(cd_read_libc_environ());
    }
}

char **__crypdom_wrap_argv(int argc, char **raw_argv) {
    __crypdom_init_environ();
    if (!raw_argv || argc < 0)
        return NULL;
    size_t n = (size_t)argc;
    char **cd_argv = (char **)malloc((n + 1) * sizeof(char *));
    if (!cd_argv)
        return NULL;
    for (size_t i = 0; i < n; i++) {
        char *raw_s = cd_read_raw_strptr(raw_argv, i);
        cd_argv[i] = raw_s ? strdup(raw_s) : NULL;
    }
    cd_argv[n] = NULL;
    return cd_argv;
}

int __crypdom_posix_memalign(void **memptr, size_t alignment, size_t size) {
    uintptr_t raw_p = 0;
    int rc = posix_memalign((void **)&raw_p, alignment, size);
    if (rc == 0 && memptr) {
        void *p = (void *)raw_p;
        if (p)
            __asm__ __volatile__(".insn r 0x5b, 0, 0, %0, %0, x0" : "+r"(p));
        *memptr = p;
    }
    return rc;
}
