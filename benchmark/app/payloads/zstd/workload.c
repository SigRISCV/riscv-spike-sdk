#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zstd.h"

int main(int argc, char **argv)
{
    const size_t size = 1024 * 1024;
    int repetitions = argc > 1 ? atoi(argv[1]) : 8;
    uint32_t state = 1;
    unsigned char *input = (unsigned char *)malloc(size);
    unsigned char *output = (unsigned char *)malloc(size);
    size_t capacity = ZSTD_compressBound(size);
    void *compressed = malloc(capacity);
    size_t compressed_size = 0;
    if (!input || !output || !compressed || repetitions < 1 || repetitions > 10000) return 2;
    for (size_t index = 0; index < size; ++index) {
        state = state * 1664525u + 1013904223u;
        input[index] = index % 64 < 48 ? (unsigned char)(index % 26 + 'a') : (unsigned char)(state >> 24);
    }
    for (int repetition = 0; repetition < repetitions; ++repetition) {
        compressed_size = ZSTD_compress(compressed, capacity, input, size, 2);
        if (ZSTD_isError(compressed_size)) return 1;
        size_t restored = ZSTD_decompress(output, size, compressed, compressed_size);
        if (ZSTD_isError(restored) || restored != size || memcmp(input, output, size)) return 1;
    }
    printf("APP_OK zstd repetitions=%d bytes=%zu compressed=%zu\n", repetitions, size, compressed_size);
    free(compressed);
    free(output);
    free(input);
    return 0;
}
