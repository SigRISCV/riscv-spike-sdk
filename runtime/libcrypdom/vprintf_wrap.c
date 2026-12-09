#include <dlfcn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CD_VPRINTF_MAX_ARGS 64

static void cd_unpack_printf_va(const char *fmt, va_list ap_in,
                                uint64_t *raw_out, int max_args) {
    va_list ap;
    va_copy(ap, ap_in);
    int k = 0;
    const char *p = fmt;
    while (p && *p && k < max_args) {
        if (*p != '%') {
            p++;
            continue;
        }
        p++;
        if (*p == '%') {
            p++;
            continue;
        }
        while (*p == '-' || *p == '+' || *p == ' ' || *p == '#' || *p == '0')
            p++;
        if (*p == '*') {
            if (k < max_args)
                raw_out[k++] = (uint64_t)(long)va_arg(ap, int);
            p++;
        } else {
            while (*p >= '0' && *p <= '9')
                p++;
        }
        if (*p == '.') {
            p++;
            if (*p == '*') {
                if (k < max_args)
                    raw_out[k++] = (uint64_t)(long)va_arg(ap, int);
                p++;
            } else {
                while (*p >= '0' && *p <= '9')
                    p++;
            }
        }
        int is_long_double = 0;
        if (*p == 'h') {
            p++;
            if (*p == 'h') p++;
        } else if (*p == 'l') {
            p++;
            if (*p == 'l') p++;
        } else if (*p == 'L') {
            is_long_double = 1;
            p++;
        } else if (*p == 'z' || *p == 't' || *p == 'j' || *p == 'q') {
            p++;
        }
        char conv = *p ? *p++ : '\0';
        if (k >= max_args)
            break;
        switch (conv) {
        case 's':
        case 'p':
        case 'n': {
            void *ptr = va_arg(ap, void *);
            raw_out[k++] = (uint64_t)(uintptr_t)ptr;
            break;
        }
        case 'e': case 'E': case 'f': case 'F':
        case 'g': case 'G': case 'a': case 'A': {
            if (is_long_double && k + 1 < max_args) {
                long double ld = va_arg(ap, long double);
                memcpy(&raw_out[k], &ld, sizeof(ld));
                k += 2;
            } else {
                double d = va_arg(ap, double);
                uint64_t bits = 0;
                memcpy(&bits, &d, sizeof(bits));
                raw_out[k++] = bits;
            }
            break;
        }
        case 'd': case 'i': case 'u': case 'o':
        case 'x': case 'X': case 'c': {
            raw_out[k++] = (uint64_t)va_arg(ap, unsigned long);
            break;
        }
        default:
            break;
        }
    }
    va_end(ap);
}

__raw static int cd_call_libc_vfprintf(FILE *stream, const char *fmt, uint64_t *raw_args) {
    typedef int (*fn_t)(FILE *, const char *, va_list);
    static fn_t real_fn = NULL;
    if (!real_fn)
        real_fn = (fn_t)dlsym(RTLD_NEXT, "vfprintf");
    return real_fn(stream, fmt, (va_list)raw_args);
}

__raw static int cd_call_libc_vsprintf(char *str, const char *fmt, uint64_t *raw_args) {
    typedef int (*fn_t)(char *, const char *, va_list);
    static fn_t real_fn = NULL;
    if (!real_fn)
        real_fn = (fn_t)dlsym(RTLD_NEXT, "vsprintf");
    return real_fn(str, fmt, (va_list)raw_args);
}

__raw static int cd_call_libc_vsnprintf(char *str, size_t size, const char *fmt, uint64_t *raw_args) {
    typedef int (*fn_t)(char *, size_t, const char *, va_list);
    static fn_t real_fn = NULL;
    if (!real_fn)
        real_fn = (fn_t)dlsym(RTLD_NEXT, "vsnprintf");
    return real_fn(str, size, fmt, (va_list)raw_args);
}

int __crypdom_vfprintf(FILE *stream, const char *fmt, va_list ap) {
    uint64_t raw_args[CD_VPRINTF_MAX_ARGS];
    cd_unpack_printf_va(fmt, ap, raw_args, CD_VPRINTF_MAX_ARGS);
    return cd_call_libc_vfprintf(stream, fmt, raw_args);
}

int __crypdom_vprintf(const char *fmt, va_list ap) {
    return __crypdom_vfprintf(stdout, fmt, ap);
}

int __crypdom_vsprintf(char *str, const char *fmt, va_list ap) {
    uint64_t raw_args[CD_VPRINTF_MAX_ARGS];
    cd_unpack_printf_va(fmt, ap, raw_args, CD_VPRINTF_MAX_ARGS);
    return cd_call_libc_vsprintf(str, fmt, raw_args);
}

int __crypdom_vsnprintf(char *str, size_t size, const char *fmt, va_list ap) {
    uint64_t raw_args[CD_VPRINTF_MAX_ARGS];
    cd_unpack_printf_va(fmt, ap, raw_args, CD_VPRINTF_MAX_ARGS);
    return cd_call_libc_vsnprintf(str, size, fmt, raw_args);
}
