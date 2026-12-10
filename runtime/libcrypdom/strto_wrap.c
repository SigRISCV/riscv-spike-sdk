#include <stddef.h>
#include <stdint.h>
#include <inttypes.h>
#include <stdlib.h>

static inline char *cd_reattach_oid(const char *base, uintptr_t raw_end) {
    if (!base)
        return (char *)0;
    uintptr_t base_raw;
    __asm__("rstoid %0, %1" : "=r"(base_raw) : "r"(base));
    ptrdiff_t delta = (ptrdiff_t)(raw_end - base_raw);
    return (char *)(base + delta);
}

long __crypdom_strtol(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    long res = strtol(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

unsigned long __crypdom_strtoul(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    unsigned long res = strtoul(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

long long __crypdom_strtoll(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    long long res = strtoll(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

unsigned long long __crypdom_strtoull(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    unsigned long long res = strtoull(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

double __crypdom_strtod(const char *nptr, char **endptr) {
    uintptr_t raw_end = 0;
    double res = strtod(nptr, endptr ? (char **)&raw_end : (char **)0);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

float __crypdom_strtof(const char *nptr, char **endptr) {
    uintptr_t raw_end = 0;
    float res = strtof(nptr, endptr ? (char **)&raw_end : (char **)0);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

intmax_t __crypdom_strtoimax(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    intmax_t res = strtoimax(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}

uintmax_t __crypdom_strtoumax(const char *nptr, char **endptr, int base) {
    uintptr_t raw_end = 0;
    uintmax_t res = strtoumax(nptr, endptr ? (char **)&raw_end : (char **)0, base);
    if (endptr)
        *endptr = cd_reattach_oid(nptr, raw_end);
    return res;
}
