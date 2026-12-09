#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef int (*fn_t)(int);

struct Node {
    int id;
    int pad;
    int *data_ptr;
    fn_t callback;
    __rand uint64_t secret_key;
    __rand double secret_fp;
    __raw int *raw_ptr;
    uint64_t plain_u64;
    char tail[16];
};

int g_val = 42;
int helper_fn(int x) { return x + 1; }

struct Node g_node = {
    .id = 7,
    .pad = 0,
    .data_ptr = &g_val,
    .callback = helper_fn,
    .secret_key = 0x123456789abcdef0ULL,
    .secret_fp = 3.14159,
    .raw_ptr = 0,
    .plain_u64 = 99,
    .tail = "crypdom"
};

int *g_null_ptr = 0;
_Thread_local int *g_tls_ptr = 0;

__raw uint64_t raw_leaf(uint64_t *p) {
    return *p + 1;
}

int test_loads_stores(struct Node *n, int *p, fn_t f, uint64_t k, double d) {
    n->data_ptr = p;
    n->callback = f;
    n->secret_key = k;
    n->secret_fp = d;
    n->plain_u64 = k + 1;
    int *q = n->data_ptr;
    fn_t g = n->callback;
    uint64_t s = n->secret_key;
    double sf = n->secret_fp;
    return *q + g((int)s) + (int)sf + (int)(n->raw_ptr != 0);
}

void test_agg_copy(struct Node *dst, const struct Node *src) {
    *dst = *src;
}

void test_typed_memops(struct Node *dst, const struct Node *src, size_t n) {
    memcpy(dst, src, sizeof(struct Node));
    memmove(dst, src, n * sizeof(struct Node));
    memset(dst, 0, sizeof(struct Node));
}

struct Node *test_heap_and_stack(int n) {
    struct Node local_zero = {0};
    struct Node *h1 = (struct Node *)malloc(sizeof(struct Node));
    struct Node *h2 = (struct Node *)calloc((size_t)n, sizeof(struct Node));
    h2 = (struct Node *)realloc(h2, (size_t)(n + 1) * sizeof(struct Node));
    if (h1) {
        h1->data_ptr = &g_val;
        h1->callback = helper_fn;
        h1->secret_key = local_zero.secret_key ^ g_node.secret_key;
    }
    g_tls_ptr = &g_val;
    return h2 ? h2 : h1;
}

void sink_ptr(int *p);
int test_escaping_alloca(int v) {
    int local = v;
    sink_ptr(&local);
    return local;
}
