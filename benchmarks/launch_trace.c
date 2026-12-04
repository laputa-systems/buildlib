/* macOS launch observer for untimed XSH admission controls.
 *
 * strace is unavailable on macOS and dtruss requires disabling System Integrity
 * Protection, so this library is loaded with DYLD_INSERT_LIBRARIES instead. It
 * appends one line per event to $BUILDLIB_LAUNCH_TRACE:
 *
 *   image PATH       the executable that loaded this library
 *   open PATH        a successful open/openat, resolved with F_GETPATH
 *   exec PATH        an execve attempt (logged before the call)
 *   exec-failed PATH an execve that returned
 *   spawn PATH       a successful posix_spawn/posix_spawnp
 *
 * dyld drops DYLD_* variables when it starts a SIP-protected program such as
 * /bin/sh, so launches made by those programs are not observed.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>

#define INTERPOSE(replacement, original)                                           \
    __attribute__((used)) static struct {                                          \
        const void *replacement;                                                   \
        const void *original;                                                      \
    } interpose_##original __attribute__((section("__DATA,__interpose"))) = {      \
        (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&original}

static int trace_fd = -1;

static void record(const char *event, const char *path) {
    if (trace_fd < 0 || path == NULL) {
        return;
    }
    char line[PATH_MAX + 32];
    size_t event_length = strlen(event);
    size_t path_length = strnlen(path, PATH_MAX);
    if (event_length + path_length + 2 > sizeof line) {
        return;
    }
    memcpy(line, event, event_length);
    line[event_length] = ' ';
    memcpy(line + event_length + 1, path, path_length);
    line[event_length + 1 + path_length] = '\n';
    int saved = errno;
    size_t length = event_length + path_length + 2;
    for (size_t written = 0; written < length;) {
        ssize_t result = write(trace_fd, line + written, length - written);
        if (result < 0 && errno == EINTR) {
            continue;
        }
        if (result <= 0) {
            break;
        }
        written += (size_t)result;
    }
    errno = saved;
}

static void record_fd(int fd) {
    char path[MAXPATHLEN];
    if (fd >= 0 && fcntl(fd, F_GETPATH, path) == 0) {
        record("open", path);
    }
}

__attribute__((constructor)) static void start(void) {
    const char *destination = getenv("BUILDLIB_LAUNCH_TRACE");
    if (destination == NULL) {
        return;
    }
    trace_fd = open(destination, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
    char image[PATH_MAX];
    uint32_t size = sizeof image;
    char resolved[PATH_MAX];
    if (_NSGetExecutablePath(image, &size) == 0 && realpath(image, resolved) != NULL) {
        record("image", resolved);
    }
}

static int traced_open(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list arguments;
        va_start(arguments, flags);
        mode = (mode_t)va_arg(arguments, int);
        va_end(arguments);
    }
    int fd = open(path, flags, mode);
    record_fd(fd);
    return fd;
}

static int traced_openat(int directory, const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) {
        va_list arguments;
        va_start(arguments, flags);
        mode = (mode_t)va_arg(arguments, int);
        va_end(arguments);
    }
    int fd = openat(directory, path, flags, mode);
    record_fd(fd);
    return fd;
}

static int traced_execve(const char *path, char *const argv[], char *const envp[]) {
    record("exec", path);
    int result = execve(path, argv, envp);
    record("exec-failed", path);
    return result;
}

static int traced_posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                              const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    int result = posix_spawn(pid, path, actions, attributes, argv, envp);
    if (result == 0) {
        record("spawn", path);
    }
    return result;
}

static int traced_posix_spawnp(pid_t *pid, const char *file, const posix_spawn_file_actions_t *actions,
                               const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    int result = posix_spawnp(pid, file, actions, attributes, argv, envp);
    if (result == 0) {
        record("spawn", file);
    }
    return result;
}

INTERPOSE(traced_open, open);
INTERPOSE(traced_openat, openat);
INTERPOSE(traced_execve, execve);
INTERPOSE(traced_posix_spawn, posix_spawn);
INTERPOSE(traced_posix_spawnp, posix_spawnp);
