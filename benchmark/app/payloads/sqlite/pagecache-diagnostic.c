#include <sys/types.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    struct statfs filesystem;
    struct stat metadata;
    if (argc != 2) return 2;
    int descriptor = open(argv[1], O_RDONLY);
    if (descriptor < 0 || fstat(descriptor, &metadata) || fstatfs(descriptor, &filesystem)) return 1;
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    size_t page_count = ((size_t)metadata.st_size + page_size - 1) / page_size;
    void *mapping = mmap(NULL, (size_t)metadata.st_size, PROT_READ, MAP_PRIVATE, descriptor, 0);
    char *residency = calloc(page_count, 1);
    if (mapping == MAP_FAILED || residency == NULL || mincore(mapping, (size_t)metadata.st_size, residency)) return 1;
    printf("CACHE_BEGIN path=%s block_size=%ld page_size=%zu\n", argv[1], (long)filesystem.f_bsize, page_size);
    for (size_t index = 0; index < page_count && index < 64; ++index) {
        printf("CACHE_PAGE %zu %#zx %u\n", index, index * page_size, (unsigned char)residency[index]);
    }
    puts("CACHE_END");
    munmap(mapping, (size_t)metadata.st_size);
    free(residency);
    close(descriptor);
    return 0;
}
