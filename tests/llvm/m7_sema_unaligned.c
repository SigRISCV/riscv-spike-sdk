#include <stdint.h>
struct __attribute__((packed)) BadPtr {
    char tag;
    int *p;
};
