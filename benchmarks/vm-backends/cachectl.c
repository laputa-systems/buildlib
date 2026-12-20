/*
 * Small unprivileged page-cache probe, warmer and evictor for the VM backend
 * benchmark.
 *
 *   cachectl resident PATH  prints the bytes of PATH currently resident in the
 *                           host page cache, measured with mmap + mincore.
 *   cachectl warm PATH      reads PATH so its pages are resident in the cache.
 *   cachectl evict PATH     flushes PATH and asks the kernel to drop its clean
 *                           page-cache pages with posix_fadvise(DONTNEED).
 *
 * None of these operations needs root. fincore could report the same
 * residency, but this host rejects cachestat with EPERM for files the caller
 * does not own; mincore on a private mapping is always available to a reader.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static int resident(const char *path)
{
    int fd = open(path, O_RDONLY);
    struct stat st;
    long page;
    size_t length, pages, i;
    void *map;
    unsigned char *vec;
    unsigned long long count = 0;

    if (fd < 0) {
        fprintf(stderr, "cachectl: open %s: %s\n", path, strerror(errno));
        return 1;
    }
    if (fstat(fd, &st) < 0) {
        fprintf(stderr, "cachectl: fstat %s: %s\n", path, strerror(errno));
        close(fd);
        return 1;
    }
    page = sysconf(_SC_PAGESIZE);
    if (page <= 0) {
        fprintf(stderr, "cachectl: page size unavailable\n");
        close(fd);
        return 1;
    }
    if (st.st_size <= 0) {
        printf("0\n");
        close(fd);
        return 0;
    }
    length = (size_t)st.st_size;
    map = mmap(NULL, length, PROT_READ, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        fprintf(stderr, "cachectl: mmap %s: %s\n", path, strerror(errno));
        close(fd);
        return 1;
    }
    pages = (length + (size_t)page - 1) / (size_t)page;
    vec = calloc(pages, 1);
    if (vec == NULL || mincore(map, length, vec) != 0) {
        fprintf(stderr, "cachectl: mincore %s: %s\n", path, strerror(errno));
        free(vec);
        munmap(map, length);
        close(fd);
        return 1;
    }
    for (i = 0; i < pages; i++) {
        if (vec[i] & 1)
            count++;
    }
    {
        unsigned long long bytes = count * (unsigned long long)page;
        if (bytes > (unsigned long long)length)
            bytes = (unsigned long long)length;
        printf("%llu\n", bytes);
    }
    free(vec);
    munmap(map, length);
    close(fd);
    return 0;
}

static int warm(const char *path)
{
    int fd = open(path, O_RDONLY);
    char *buffer;
    ssize_t n;

    if (fd < 0) {
        fprintf(stderr, "cachectl: open %s: %s\n", path, strerror(errno));
        return 1;
    }
    buffer = malloc(1024 * 1024);
    if (buffer == NULL) {
        fprintf(stderr, "cachectl: malloc failed\n");
        close(fd);
        return 1;
    }
    while ((n = read(fd, buffer, 1024 * 1024)) > 0)
        ;
    free(buffer);
    close(fd);
    if (n < 0) {
        fprintf(stderr, "cachectl: read %s: %s\n", path, strerror(errno));
        return 1;
    }
    return 0;
}

static int evict(const char *path)
{
    int fd = open(path, O_RDWR);

    if (fd < 0)
        fd = open(path, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "cachectl: open %s: %s\n", path, strerror(errno));
        return 1;
    }
    /* Dirty pages are not dropped by DONTNEED; write them back first. */
    (void)fsync(fd);
    int rc = posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
    close(fd);
    if (rc != 0) {
        fprintf(stderr, "cachectl: fadvise %s: %s\n", path, strerror(rc));
        return 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 3 && strcmp(argv[1], "resident") == 0)
        return resident(argv[2]);
    if (argc == 3 && strcmp(argv[1], "warm") == 0)
        return warm(argv[2]);
    if (argc == 3 && strcmp(argv[1], "evict") == 0)
        return evict(argv[2]);
    fprintf(stderr, "usage: %s resident|warm|evict PATH\n", argv[0]);
    return 2;
}
