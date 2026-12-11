#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

extern int execve(const char *path, char *const argv[], char *const envp[]);
extern int execv(const char *path, char *const argv[]);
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
    uintptr_t argv_stack[256];
    uintptr_t *argv_heap = NULL;
    uintptr_t *raw_argv = cd_unwrap_strv(argv, argv_stack, 256, &argv_heap);
    int rc = execv(path, (char *const *)raw_argv);
    if (argv_heap) free(argv_heap);
    return rc;
}

int __crypdom_execvp(const char *file, char *const argv[]) {
    uintptr_t argv_stack[256];
    uintptr_t *argv_heap = NULL;
    uintptr_t *raw_argv = cd_unwrap_strv(argv, argv_stack, 256, &argv_heap);
    int rc = execvp(file, (char *const *)raw_argv);
    if (argv_heap) free(argv_heap);
    return rc;
}
