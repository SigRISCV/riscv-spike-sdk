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

/* CrypDom execve/execv/execvp wrappers (redirected by RISCVCrypDomLateLower). */
extern int execve(const char *path, char *const argv[], char *const envp[]);
extern int execvp(const char *file, char *const argv[]);

static uintptr_t *cd_unwrap_strv(char *const arr[], uintptr_t *stack_buf,
                                 size_t stack_cap, uintptr_t **heap_out) {
    *heap_out = NULL;
    if (!arr)
        return NULL;
    size_t n = 0;
    while (arr[n] != NULL)
        n++;
    uintptr_t *out = stack_buf;
    if (n + 1 > stack_cap) {
        out = (uintptr_t *)malloc((n + 1) * sizeof(uintptr_t));
        if (!out)
            return NULL;
        *heap_out = out;
    }
    for (size_t i = 0; i < n; i++)
        out[i] = (uintptr_t)arr[i];
    out[n] = 0;
    return out;
}

int __crypdom_execve(const char *path, char *const argv[], char *const envp[]) {
    uintptr_t argv_stack[256];
    uintptr_t envp_stack[256];
    uintptr_t *argv_heap = NULL;
    uintptr_t *envp_heap = NULL;
    uintptr_t *raw_argv = cd_unwrap_strv(argv, argv_stack, 256, &argv_heap);
    uintptr_t *raw_envp = cd_unwrap_strv(envp, envp_stack, 256, &envp_heap);
    int rc = execve(path, (char *const *)raw_argv, (char *const *)raw_envp);
    if (argv_heap) free(argv_heap);
    if (envp_heap) free(envp_heap);
    return rc;
}

int __crypdom_execv(const char *path, char *const argv[]) {
    __crypdom_init_environ();
    return __crypdom_execve(path, argv, __crypdom_environ);
}

int __crypdom_execvp(const char *file, char *const argv[]) {
    uintptr_t argv_stack[256];
    uintptr_t *argv_heap = NULL;
    uintptr_t *raw_argv = cd_unwrap_strv(argv, argv_stack, 256, &argv_heap);
    int rc = execvp(file, (char *const *)raw_argv);
    if (argv_heap) free(argv_heap);
    return rc;
}
