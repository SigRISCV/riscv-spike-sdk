#ifndef M8_E2E_H
#define M8_E2E_H

#include <stddef.h>
#include <stdint.h>

typedef int (*op_fn_t)(int, int);

struct Record {
    int id;
    int tag;
    int *val_ptr;
    op_fn_t fn;
    __rand uint64_t secret_u64;
    __rand double secret_f64;
    __raw int *raw_ptr;
    uint64_t plain_u64;
    char label[16];
};

extern int g_shared_val;
extern int g_shared_arr[8];
extern struct Record g_shared_rec;
extern int *g_shared_null_ptr;
extern const op_fn_t g_ro_ops[3];
extern _Thread_local int *g_tls_shared_ptr;

int tu2_add(int a, int b);
int tu2_mul(int a, int b);
int tu2_sub(int a, int b);
int tu2_check_globals(void);
int tu2_sum_rec_array(const struct Record *arr, size_t n);

#endif
