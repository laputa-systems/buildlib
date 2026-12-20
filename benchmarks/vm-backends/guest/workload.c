/*
 * Validated workloads for the VM backend comparison, selected at dispatch.
 *
 * Usage: workload <name>
 *   fnv       hashes a generated 16 MiB buffer twice with FNV-1a
 *   metadata  creates, stats, renames and unlinks many small files on tmpfs
 *   ipc       runs a socketpair ping-pong between parent and child
 *
 * Each workload validates its own result against a fixed constant and prints
 * BENCH_WORK_OK id=<name> ... on success or BENCH_WORK_BAD id=<name> ... and
 * exits 1 on failure. A guest that restored with lost or corrupted memory, or
 * a CPU/filesystem/IPC path that misbehaved, fails validation.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define FNV_BUFFER_BYTES (16u * 1024u * 1024u)
#define FNV_EXPECTED 0x5a7c9dc5u
#define META_FILES 512u
#define META_BYTES 16u
#define META_EXPECTED 0x541b2645u
#define IPC_MESSAGES 4096u
#define IPC_EXPECTED 0x136f6dc5u

static uint32_t fnv1a_byte(uint32_t hash, unsigned char byte)
{
    hash ^= byte;
    hash *= 16777619u;
    return hash;
}

static uint32_t fnv1a_bytes(uint32_t hash, const unsigned char *data, size_t length)
{
    for (size_t i = 0; i < length; i++)
        hash = fnv1a_byte(hash, data[i]);
    return hash;
}

static uint32_t run_fnv_once(unsigned char *buffer)
{
    uint32_t hash = 2166136261u;
    unsigned int i;

    for (i = 0; i < FNV_BUFFER_BYTES; i++) {
        buffer[i] = (unsigned char)((i * 31u + 7u) ^ (i >> 8));
    }
    for (i = 0; i < FNV_BUFFER_BYTES; i++)
        hash = fnv1a_byte(hash, buffer[i]);
    return hash;
}

static int workload_fnv(void)
{
    static unsigned char buffer[FNV_BUFFER_BYTES];
    uint32_t hash = run_fnv_once(buffer);

    if (hash != FNV_EXPECTED || run_fnv_once(buffer) != hash) {
        printf("BENCH_WORK_BAD id=fnv hash=%08x\n", hash);
        return 1;
    }
    printf("BENCH_WORK_OK id=fnv hash=%08x\n", hash);
    return 0;
}

static void meta_content(unsigned int index, unsigned char *data)
{
    for (unsigned int j = 0; j < META_BYTES; j++)
        data[j] = (unsigned char)(((index * 31u + j * 7u + 3u) ^ (index >> 3)) & 0xffu);
}

static int workload_metadata(void)
{
    char from[128];
    char to[128];
    unsigned char expected[META_BYTES];
    unsigned char actual[META_BYTES];
    uint32_t hash = 2166136261u;
    int failures = 0;

    if (mkdir("/tmp/bench-meta", 0700) < 0 && errno != EEXIST) {
        printf("BENCH_WORK_BAD id=metadata reason=mkdir errno=%d\n", errno);
        return 1;
    }
    for (unsigned int i = 0; i < META_FILES; i++) {
        int fd;
        snprintf(from, sizeof(from), "/tmp/bench-meta/f%u", i);
        meta_content(i, expected);
        fd = open(from, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd < 0 || write(fd, expected, META_BYTES) != (ssize_t)META_BYTES) {
            failures++;
            if (fd >= 0)
                close(fd);
            continue;
        }
        close(fd);
    }
    for (unsigned int i = 0; i < META_FILES; i++) {
        struct stat st;
        int fd;
        ssize_t got;
        snprintf(from, sizeof(from), "/tmp/bench-meta/f%u", i);
        snprintf(to, sizeof(to), "/tmp/bench-meta/r%u", i);
        meta_content(i, expected);
        if (stat(from, &st) != 0 || st.st_size != (off_t)META_BYTES)
            failures++;
        if (rename(from, to) != 0)
            failures++;
        if (stat(to, &st) != 0 || st.st_size != (off_t)META_BYTES)
            failures++;
        fd = open(to, O_RDONLY);
        if (fd < 0) {
            failures++;
            continue;
        }
        got = read(fd, actual, META_BYTES);
        close(fd);
        if (got != (ssize_t)META_BYTES || memcmp(actual, expected, META_BYTES) != 0)
            failures++;
        hash = fnv1a_bytes(hash, actual, META_BYTES);
        if (unlink(to) != 0)
            failures++;
    }
    if (rmdir("/tmp/bench-meta") != 0)
        failures++;
    if (failures != 0 || hash != META_EXPECTED) {
        printf("BENCH_WORK_BAD id=metadata files=%u failures=%d hash=%08x\n", META_FILES, failures, hash);
        return 1;
    }
    printf("BENCH_WORK_OK id=metadata files=%u bytes=%u hash=%08x\n",
           META_FILES, META_FILES * META_BYTES, hash);
    return 0;
}

static void encode_u32(unsigned char *out, uint32_t value)
{
    out[0] = (unsigned char)(value & 0xffu);
    out[1] = (unsigned char)((value >> 8) & 0xffu);
    out[2] = (unsigned char)((value >> 16) & 0xffu);
    out[3] = (unsigned char)((value >> 24) & 0xffu);
}

static uint32_t decode_u32(const unsigned char *in)
{
    return (uint32_t)in[0] | ((uint32_t)in[1] << 8) | ((uint32_t)in[2] << 16) | ((uint32_t)in[3] << 24);
}

static int write_all(int fd, const unsigned char *data, size_t length)
{
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = write(fd, data + sent, length - sent);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            return -1;
        sent += (size_t)n;
    }
    return 0;
}

static int read_all(int fd, unsigned char *data, size_t length)
{
    size_t got = 0;
    while (got < length) {
        ssize_t n = read(fd, data + got, length - got);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            return -1;
        got += (size_t)n;
    }
    return 0;
}

static int workload_ipc(void)
{
    int sv[2];
    unsigned char out[4];
    unsigned char in[4];
    uint32_t hash = 2166136261u;
    int failures = 0;
    int status = 0;
    pid_t child;

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        printf("BENCH_WORK_BAD id=ipc reason=socketpair errno=%d\n", errno);
        return 1;
    }
    child = fork();
    if (child < 0) {
        printf("BENCH_WORK_BAD id=ipc reason=fork errno=%d\n", errno);
        close(sv[0]);
        close(sv[1]);
        return 1;
    }
    if (child == 0) {
        close(sv[0]);
        for (uint32_t i = 0; i < IPC_MESSAGES; i++) {
            if (read_all(sv[1], in, sizeof(in)) != 0 || decode_u32(in) != i)
                _exit(1);
            if (write_all(sv[1], in, sizeof(in)) != 0)
                _exit(1);
        }
        close(sv[1]);
        _exit(0);
    }
    close(sv[1]);
    for (uint32_t i = 0; i < IPC_MESSAGES; i++) {
        encode_u32(out, i);
        if (write_all(sv[0], out, sizeof(out)) != 0 || read_all(sv[0], in, sizeof(in)) != 0) {
            failures++;
            break;
        }
        if (decode_u32(in) != i)
            failures++;
        hash = fnv1a_bytes(hash, in, sizeof(in));
    }
    close(sv[0]);
    while (waitpid(child, &status, 0) < 0 && errno == EINTR)
        ;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0)
        failures++;
    if (failures != 0 || hash != IPC_EXPECTED) {
        printf("BENCH_WORK_BAD id=ipc messages=%u failures=%d checksum=%08x\n",
               IPC_MESSAGES, failures, hash);
        return 1;
    }
    printf("BENCH_WORK_OK id=ipc messages=%u checksum=%08x\n", IPC_MESSAGES, hash);
    return 0;
}

int main(int argc, char **argv)
{
    const char *name = argc > 1 ? argv[1] : "";
    int code;

    if (strcmp(name, "fnv") == 0)
        code = workload_fnv();
    else if (strcmp(name, "metadata") == 0)
        code = workload_metadata();
    else if (strcmp(name, "ipc") == 0)
        code = workload_ipc();
    else {
        printf("BENCH_WORK_BAD id=%s reason=unknown-workload\n", name[0] == '\0' ? "none" : name);
        return 1;
    }
    fflush(stdout);
    return code;
}
