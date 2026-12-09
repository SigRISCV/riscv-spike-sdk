#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

static inline void cd_swap_bytes(unsigned char *a, unsigned char *b, size_t sz) {
    if (a == b)
        return;
    while (sz--) {
        unsigned char t = *a;
        *a++ = *b;
        *b++ = t;
    }
}

static void cd_sift_down(unsigned char *base, size_t start, size_t end,
                         size_t size, int (*cmp)(const void *, const void *)) {
    size_t root = start;
    while (root * 2 + 1 <= end) {
        size_t child = root * 2 + 1;
        size_t sw = root;
        if (cmp(base + sw * size, base + child * size) < 0)
            sw = child;
        if (child + 1 <= end &&
            cmp(base + sw * size, base + (child + 1) * size) < 0)
            sw = child + 1;
        if (sw == root)
            return;
        cd_swap_bytes(base + root * size, base + sw * size, size);
        root = sw;
    }
}

/* CrypDom-compiled heapsort qsort(): guaranteed O(n log n) worst case, O(1)
 * stack space, executes comparator callback cleanly in CrypDom EN=1 mode. */
__attribute__((weak))
void qsort(void *base_ptr, size_t nmemb, size_t size,
           int (*cmp)(const void *, const void *)) {
    if (!base_ptr || nmemb < 2 || size == 0 || !cmp)
        return;
    unsigned char *base = (unsigned char *)base_ptr;
    for (size_t start = (nmemb - 2) / 2 + 1; start > 0; start--) {
        cd_sift_down(base, start - 1, nmemb - 1, size, cmp);
    }
    for (size_t end = nmemb - 1; end > 0; end--) {
        cd_swap_bytes(base, base + end * size, size);
        cd_sift_down(base, 0, end - 1, size, cmp);
    }
}
