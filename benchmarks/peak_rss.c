/* Linux carries the caller's resident high-water mark into its child across exec, so only a small
 * parent can read a command's own peak. The Python harness is not one. */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    pid_t child = fork();
    if (child < 0) return 126;
    if (child == 0) {
        execv(argv[2], argv + 2);
        perror(argv[2]);
        _exit(127);
    }
    int status;
    struct rusage usage;
    if (wait4(child, &status, 0, &usage) != child) return 126;
    FILE *report = fopen(argv[1], "w");
    if (!report) return 126;
    long scale = 1024;
#ifdef __APPLE__
    scale = 1;
#endif
    int written = fprintf(report, "%ld\n", usage.ru_maxrss * scale);
    if (fclose(report) != 0 || written < 0) return 126;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
