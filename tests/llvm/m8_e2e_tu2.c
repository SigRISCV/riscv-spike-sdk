#include "m8_e2e.h"

int g_shared_val = 1234;
int g_shared_arr[8] = {10, 20, 30, 40, 50, 60, 70, 80};
int *g_shared_null_ptr = NULL;
_Thread_local int *g_tls_shared_ptr = NULL;

int tu2_add(int a, int b) { return a + b; }
int tu2_mul(int a, int b) { return a * b; }
int tu2_sub(int a, int b) { return a - b; }

const op_fn_t g_ro_ops[3] = { tu2_add, tu2_mul, tu2_sub };

struct Record g_shared_rec = {
    .id = 42,
    .tag = 9,
    .val_ptr = &g_shared_val,
    .fn = tu2_add,
    .secret_u64 = 0xfeedfacecafebeefULL,
    .secret_f64 = 2.5,
    .raw_ptr = NULL,
    .plain_u64 = 777,
    .label = "tu2_rec"
};

int tu2_check_globals(void) {
    if (*g_shared_rec.val_ptr != 1234) return -1;
    if (g_shared_rec.fn(10, 5) != 15) return -2;
    if (g_shared_rec.secret_u64 != 0xfeedfacecafebeefULL) return -3;
    if (g_shared_rec.secret_f64 != 2.5) return -4;
    if (g_shared_null_ptr != NULL) return -5;
    if (g_ro_ops[0](3, 4) != 7 || g_ro_ops[1](3, 4) != 12 || g_ro_ops[2](9, 4) != 5)
        return -6;
    g_tls_shared_ptr = &g_shared_arr[3];
    if (*g_tls_shared_ptr != 40) return -7;
    return 0;
}

int tu2_sum_rec_array(const struct Record *arr, size_t n) {
    int sum = 0;
    for (size_t i = 0; i < n; i++) {
        if (arr[i].val_ptr)
            sum += *arr[i].val_ptr;
        if (arr[i].fn)
            sum += arr[i].fn(arr[i].id, 1);
    }
    return sum;
}
