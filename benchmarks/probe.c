#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

static int register_session(const char *registry) {
    pid_t pid = getpid();
    pid_t session = getsid(0);
    if (!registry || pid != session)
        return 0;
    int fd = open(registry, O_CREAT | O_APPEND | O_WRONLY, 0600);
    if (fd < 0)
        return -1;
    int result = dprintf(fd, "%ld %ld\n", (long)pid, (long)session);
    return close(fd) || result < 0 ? -1 : 0;
}

static int stuck_grandchild(const char *registry) {
    int ready[2];
    if (pipe(ready) < 0)
        return 8;
    pid_t child = fork();
    if (child < 0)
        return 8;
    if (child == 0) {
        close(ready[0]);
        if (setsid() < 0 || register_session(registry) || write(ready[1], "1", 1) != 1)
            _exit(8);
        close(ready[1]);
        for (;;)
            pause();
    }
    close(ready[1]);
    char ok;
    if (read(ready[0], &ok, 1) != 1 || close(ready[0]))
        return 8;
    puts("{\"ready\":true}");
    return 0;
}

int main(int argc, char **argv) {
    if (register_session(getenv("SHOOTOUT_FIXTURE_SESSIONS")))
        return 8;
    if (argc == 1)
        return 0;
    if (argc == 3 && strcmp(argv[1], "--stuck-grandchild") == 0)
        return stuck_grandchild(argv[2]);
    if (argc == 2 && strcmp(argv[1], "--hold-stdout") == 0) {
        pid_t child = fork();
        if (child < 0)
            return 8;
        if (child == 0)
            for (;;)
                pause();
        return 0;
    }
    if (argc < 4)
        return 2;
    char cwd[4096];
    const char *mark = getenv("SHOOTOUT_MARK");
    if (!mark || strcmp(mark, "project") || !getcwd(cwd, sizeof(cwd)) ||
        strcmp(cwd, argv[2]))
        return 3;
    if (strcmp(argv[3], "verify") == 0)
        return 0;
    if (strcmp(argv[3], "state") == 0 && access("ready-state", F_OK))
        return 1;
    for (int i = 4; i < argc; i++)
        if (access(argv[i], F_OK))
            return 4;
    if (strcmp(argv[3], "resource") == 0) {
        int lock = open("resource-active", O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (lock < 0)
            return 5;
        struct timespec pause = {0, 30000000};
        if (close(lock) || nanosleep(&pause, NULL) || unlink("resource-active"))
            return 6;
    }
    char executable[4096];
#ifdef __APPLE__
    uint32_t capacity = sizeof(executable);
    if (_NSGetExecutablePath(executable, &capacity))
        return 7;
#else
    ssize_t length = readlink("/proc/self/exe", executable, sizeof(executable) - 1);
    if (length < 0)
        return 7;
    executable[length] = '\0';
#endif
    if (strcmp(argv[3], "interval") == 0) {
        struct timespec start, finish, pause = {0, 10000000};
        if (clock_gettime(CLOCK_MONOTONIC, &start) || nanosleep(&pause, NULL) ||
            clock_gettime(CLOCK_MONOTONIC, &finish))
            return 8;
        int fd = open(argv[1], O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (fd < 0 || dprintf(fd, "%s\n%lld %lld\n", executable,
                             start.tv_sec * 1000000000LL + start.tv_nsec,
                             finish.tv_sec * 1000000000LL + finish.tv_nsec) < 0 || close(fd))
            return 8;
        return 0;
    }
    int fd = open(argv[1], O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd < 0 || dprintf(fd, "%s\n", executable) < 0 || close(fd))
        return 7;
    return strcmp(argv[3], "fail") == 0 ? 1 : 0;
}
