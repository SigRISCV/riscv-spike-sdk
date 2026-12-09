#include <stddef.h>
#include <stdlib.h>

/* CrypDom-compiled bsearch(): passes CrypDom-tagged element pointers directly
 * to comparator in EN=1 mode. */
__attribute__((weak))
void *bsearch(const void *key, const void *base_ptr, size_t nmemb, size_t size,
              int (*cmp)(const void *, const void *)) {
    if (!base_ptr || nmemb == 0 || size == 0 || !cmp)
        return NULL;
    const unsigned char *base = (const unsigned char *)base_ptr;
    size_t lo = 0, hi = nmemb;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        const void *elem = base + mid * size;
        int c = cmp(key, elem);
        if (c == 0)
            return (void *)elem;
        if (c < 0)
            hi = mid;
        else
            lo = mid + 1;
    }
    return NULL;
}
