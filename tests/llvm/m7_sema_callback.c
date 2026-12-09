#include <stdlib.h>
#include <signal.h>

__raw void register_ext_cb(void (*cb)(int));

void protected_cb(int x) { (void)x; }
__raw void raw_cb(int x) { (void)x; }
int cmp_cb(const void *a, const void *b) { return a == b; }
void sig_cb(int s) { (void)s; }

void test_callbacks(int *arr) {
    register_ext_cb(protected_cb); // expected warning!
    register_ext_cb(raw_cb);       // OK: __raw callback
    qsort(arr, 4, sizeof(int), cmp_cb); // OK: libcrypdom
    signal(SIGINT, sig_cb);             // OK: kernel signal
}
