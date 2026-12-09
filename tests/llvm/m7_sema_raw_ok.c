#include <stdint.h>
struct __attribute__((packed)) GoodRawField {
    char tag;
    __raw int *p;
    __raw uint64_t x;
};
struct __raw __attribute__((packed)) GoodRawStruct {
    char tag;
    int *p;
};
int use_ok(struct GoodRawField *a, struct GoodRawStruct *b) {
    return (a->p != 0) + (b->p != 0);
}
