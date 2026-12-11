#include <stddef.h>

extern void __crypdom_ensure_tp_oid(void);
extern char **__crypdom_wrap_envp(char **raw_envp);

/* Raw libc environ (unencrypted pointer array owned by crt1/libc). */
extern __raw char **environ;

/* CrypDom-protected mirror of environ for CrypDom user code (redirected from
 * extern char **environ by RISCVCrypDomLateLower). Kept in its own archive
 * member so programs that never touch environ avoid malloc/strdup on startup. */
char **__crypdom_environ = NULL;
static int cd_environ_inited = 0;

__raw static char **cd_read_libc_environ(void) {
    return environ;
}

__attribute__((constructor))
void __crypdom_init_environ(void) {
    __crypdom_ensure_tp_oid();
    if (!cd_environ_inited) {
        cd_environ_inited = 1;
        __crypdom_environ = __crypdom_wrap_envp(cd_read_libc_environ());
    }
}
