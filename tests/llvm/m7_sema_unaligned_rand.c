#include <stdint.h>
struct __attribute__((packed)) BadRand {
    char tag;
    __rand uint64_t secret;
};
