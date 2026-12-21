/*
 * Validated workloads for the VM backend comparison, selected at dispatch.
 *
 * Usage: workload <name>
 *   fnv       hashes a generated 16 MiB buffer twice with FNV-1a
 *   metadata  creates, stats, renames and unlinks many small files on tmpfs
 *   ipc       runs a socketpair ping-pong between parent and child
 *   xsh-shard       runs a pinned shard of XSH's native core tests with xsht
 *   crabc-fixtures  runs the pinned Crabc C fixtures, one process each
 *   cargo-build     builds a small owned crate with cargo and runs the result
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
#include <stdlib.h>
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
#define XSH_SHARD_PASSED 131
#define CRABC_FIXTURES 125
#define CARGO_EXPECTED "HELLO WORLD\n"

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

#define CAPTURE_CAP (1u << 20)

/*
 * Runs argv with envp in cwd, stdin from /dev/null and stdout+stderr into out
 * (NUL-terminated, truncated at CAPTURE_CAP); out may be NULL to discard the
 * output. A nonzero limit_seconds kills the child with SIGALRM when it runs
 * longer. Returns the child's exit status, or -1 when it did not exit.
 */
static int run_captured(char *const argv[], char *const envp[], const char *cwd, char *out, unsigned int limit_seconds)
{
    int fds[2] = {-1, -1};
    int status = 0;
    size_t used = 0;
    pid_t pid;

    if (out != NULL && pipe(fds) != 0)
        return -1;
    pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        int null = open("/dev/null", O_RDWR);
        if (null >= 0) {
            dup2(null, STDIN_FILENO);
            if (out == NULL) {
                dup2(null, STDOUT_FILENO);
                dup2(null, STDERR_FILENO);
            }
        }
        if (out != NULL) {
            dup2(fds[1], STDOUT_FILENO);
            dup2(fds[1], STDERR_FILENO);
            close(fds[0]);
            close(fds[1]);
        }
        if (cwd != NULL && chdir(cwd) != 0)
            _exit(126);
        if (limit_seconds != 0)
            alarm(limit_seconds);
        execve(argv[0], argv, envp);
        _exit(127);
    }
    if (out != NULL) {
        char chunk[4096];
        ssize_t n;
        close(fds[1]);
        while ((n = read(fds[0], chunk, sizeof(chunk))) != 0) {
            if (n < 0) {
                if (errno == EINTR)
                    continue;
                break;
            }
            if (used + (size_t)n < CAPTURE_CAP) {
                memcpy(out + used, chunk, (size_t)n);
                used += (size_t)n;
            }
        }
        close(fds[0]);
        out[used] = '\0';
    }
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
        ;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static char *read_list(const char *path, size_t *length)
{
    char *data = malloc(CAPTURE_CAP);
    int fd = open(path, O_RDONLY);
    ssize_t n;

    *length = 0;
    if (data == NULL || fd < 0) {
        free(data);
        if (fd >= 0)
            close(fd);
        return NULL;
    }
    n = read(fd, data, CAPTURE_CAP - 1);
    close(fd);
    if (n <= 0) {
        free(data);
        return NULL;
    }
    data[n] = '\0';
    *length = (size_t)n;
    return data;
}

static void print_head_lines(const char *output, int count)
{
    for (int shown = 0; shown < count && *output != '\0'; shown++) {
        const char *end = strchr(output, '\n');
        size_t length = end != NULL ? (size_t)(end - output) : strlen(output);
        printf("E %.*s\n", length < 150 ? (int)length : 150, output);
        output += length + (end != NULL ? 1 : 0);
    }
}

static void print_failed_lines(const char *output)
{
    int shown = 0;
    for (const char *at = output; (at = strstr(at, " ... FAILED")) != NULL && shown < 12; at++, shown++) {
        const char *start = at;
        while (start > output && start[-1] != '\n')
            start--;
        if (strncmp(start, "core/tests/test-", 16) == 0)
            start += 16;
        printf("D %.*s\n", (int)(at - start) < 44 ? (int)(at - start) : 44, start);
    }
}

static int workload_xsh_shard(void)
{
    static char *envp[] = {"PATH=/opt/xsh/bin:/bin", "HOME=/tmp", "TMPDIR=/tmp", NULL};
    char *argv[256] = {"/opt/xsh/bin/xsht", "test", "--jobs", "1"};
    int argc = 4;
    size_t length;
    char *list = read_list("/opt/xsh/shard.list", &length);
    char *output = malloc(CAPTURE_CAP);
    char expected[96];
    int code;

    if (list == NULL || output == NULL) {
        printf("BENCH_WORK_BAD id=xsh-shard reason=setup\n");
        return 1;
    }
    for (char *line = strtok(list, "\n"); line != NULL && argc < 255; line = strtok(NULL, "\n"))
        argv[argc++] = line;
    argv[argc] = NULL;
    code = run_captured(argv, envp, "/opt/xsh", output, 0);
    snprintf(expected, sizeof(expected), "test result: ok. %d passed; 0 failed; 0 skipped", XSH_SHARD_PASSED);
    if (code != 0 || strstr(output, expected) == NULL) {
        const char *result = strstr(output, "test result:");
        print_failed_lines(output);
        printf("BENCH_WORK_BAD id=xsh-shard exit=%d %.120s\n", code, result != NULL ? result : "no-result");
        return 1;
    }
    printf("BENCH_WORK_OK id=xsh-shard modules=%d passed=%d\n", argc - 4, XSH_SHARD_PASSED);
    return 0;
}

static int workload_crabc_fixtures(void)
{
    static char *envp[] = {"PATH=/bin", "HOME=/tmp", "TMPDIR=/tmp", NULL};
    size_t length;
    char *list = read_list("/opt/crabc/list", &length);
    int ran = 0;
    int failures = 0;

    if (list == NULL) {
        printf("BENCH_WORK_BAD id=crabc-fixtures reason=setup\n");
        return 1;
    }
    mkdir("/tmp/crabc", 0700);
    for (char *name = strtok(list, "\n"); name != NULL; name = strtok(NULL, "\n")) {
        char path[160];
        char *argv[2] = {path, NULL};
        snprintf(path, sizeof(path), "/opt/crabc/%s", name);
        ran++;
        if (run_captured(argv, envp, "/tmp/crabc", NULL, 5) != 0) {
            failures++;
            printf("F %.40s\n", name);
        }
    }
    if (failures != 0 || ran != CRABC_FIXTURES) {
        printf("BENCH_WORK_BAD id=crabc-fixtures ran=%d failures=%d\n", ran, failures);
        return 1;
    }
    printf("BENCH_WORK_OK id=crabc-fixtures tests=%d\n", ran);
    return 0;
}

static int workload_cargo_build(void)
{
    static char *envp[] = {
        "PATH=/nonexistent", "HOME=/tmp", "TMPDIR=/tmp", "CARGO_HOME=/tmp/cargo",
        "CARGO_TARGET_DIR=/tmp/target", "CARGO_BUILD_JOBS=1", "RUSTC=/opt/rust/bin/rustc",
        "CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=/opt/rust/lib/rustlib/x86_64-unknown-linux-musl/bin/rust-lld",
        "RUSTFLAGS=-C linker-flavor=ld.lld", "CARGO_TERM_COLOR=never", NULL};
    char *build[] = {"/opt/rust/bin/cargo", "build", "--offline", "--release", "--locked", "--examples",
                     "--target", "x86_64-unknown-linux-musl", NULL};
    char *hello[] = {"/tmp/target/x86_64-unknown-linux-musl/release/examples/hello", "--shout", "world", NULL};
    char *output = malloc(CAPTURE_CAP);
    int code;

    if (output == NULL)
        return 1;
    code = run_captured(build, envp, "/opt/lexopt", output, 0);
    if (code != 0) {
        print_head_lines(output, 2);
        printf("BENCH_WORK_BAD id=cargo-build reason=build exit=%d\n", code);
        return 1;
    }
    code = run_captured(hello, envp, "/tmp", output, 0);
    if (code != 0 || strcmp(output, CARGO_EXPECTED) != 0) {
        printf("BENCH_WORK_BAD id=cargo-build reason=run exit=%d %.80s\n", code, output);
        return 1;
    }
    printf("BENCH_WORK_OK id=cargo-build example=hello output=HELLO-WORLD\n");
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
    else if (strcmp(name, "xsh-shard") == 0)
        code = workload_xsh_shard();
    else if (strcmp(name, "crabc-fixtures") == 0)
        code = workload_crabc_fixtures();
    else if (strcmp(name, "cargo-build") == 0)
        code = workload_cargo_build();
    else {
        printf("BENCH_WORK_BAD id=%s reason=unknown-workload\n", name[0] == '\0' ? "none" : name);
        return 1;
    }
    fflush(stdout);
    return code;
}
