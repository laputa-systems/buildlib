/*
 * Fixed validated workload for the VM backend comparison.
 *
 * It waits at a snapshot point, then computes a deterministic FNV-1a digest
 * over a generated 16 MiB buffer twice. It exits 0 only when both digests
 * match the constant recorded below; a guest that restored with lost or
 * corrupted memory, or a CPU that miscomputed, fails validation.
 */
#include <stdint.h>
#include <stdio.h>
#include <time.h>

#define BUFFER_BYTES (16u * 1024u * 1024u)
#define EXPECTED 0x5a7c9dc5u

static uint32_t run_once(void)
{
    static unsigned char buffer[BUFFER_BYTES];
    uint32_t hash = 2166136261u;
    unsigned int i;

    for (i = 0; i < BUFFER_BYTES; i++) {
        buffer[i] = (unsigned char)((i * 31u + 7u) ^ (i >> 8));
    }
    for (i = 0; i < BUFFER_BYTES; i++) {
        hash ^= buffer[i];
        hash *= 16777619u;
    }
    return hash;
}

int main(void)
{
    struct timespec pause = {0, 100 * 1000 * 1000};
    uint32_t hash;

    printf("BENCH_READY\n");
    fflush(stdout);
    /* Snapshot cells pause the guest here, before the workload runs. */
    nanosleep(&pause, NULL);
    hash = run_once();
    if (hash != EXPECTED || run_once() != hash) {
        printf("BENCH_WORK_BAD hash=%08x\n", hash);
        fflush(stdout);
        return 1;
    }
    printf("BENCH_WORK_OK hash=%08x\n", hash);
    fflush(stdout);
    return 0;
}
