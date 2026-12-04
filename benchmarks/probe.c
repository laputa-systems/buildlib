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

int main(int argc, char **argv) {
    if (argc == 1)
        return 0;
    if (argc < 4)
        return 2;
    char cwd[4096];
    const char *mark = getenv("SHOOTOUT_MARK");
    if (!mark || strcmp(mark, "project") || !getcwd(cwd, sizeof(cwd)) ||
        strcmp(cwd, argv[2]))
        return 3;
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
    int fd = open(argv[1], O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd < 0 || dprintf(fd, "%s\n", executable) < 0 || close(fd))
        return 7;
    return strcmp(argv[3], "fail") == 0 ? 1 : 0;
}
