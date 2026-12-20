/*
 * Minimal PID 1 for the memory-tagging system-guest experiment.
 *
 * Mounts proc/sys/dev, runs each test named in /tests.list as its own child,
 * prints one RESULT line per test with the raw wait status, and powers the
 * machine off so qemu-system-aarch64 exits. No shell is present in the
 * initramfs: the test list is the whole control surface.
 *
 * /tests.list lines: <label> <absolute-path> [timeout-seconds]
 *
 * Vendored unchanged from
 * forge/research/memory-tagging/guest-init.c (commit ac94c9fa) for the VM
 * backend benchmark, plus one harness change: when the initramfs contains
 * /hold, the guest stays alive after GUEST-DONE so the harness can sample
 * /proc for peak RSS, CPU and host writes and then stop the VMM itself.
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile pid_t child_pid = -1;

static void on_alarm(int sig)
{
    (void)sig;
    if (child_pid > 0)
        kill(child_pid, SIGKILL);
}

static void mount_quiet(const char *src, const char *target, const char *fstype)
{
    if (mount(src, target, fstype, 0, NULL) < 0 && errno != EBUSY)
        fprintf(stderr, "init: mount %s->%s: %s\n", src, target, strerror(errno));
}

static void print_file(const char *path)
{
    char buf[512];
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return;
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return;
    buf[n] = '\0';
    for (ssize_t i = 0; i < n; i++)
        if (buf[i] == '\n')
            buf[i] = ' ';
    printf("init: %s: %s\n", path, buf);
}

int main(void)
{
    struct sigaction sa;
    FILE *fp;
    char line[512];
    int total = 0;
    int failures = 0;

    mkdir("/proc", 0555);
    mkdir("/sys", 0555);
    mkdir("/dev", 0755);
    mkdir("/tmp", 01777);
    mount_quiet("proc", "/proc", "proc");
    mount_quiet("sysfs", "/sys", "sysfs");
    mount_quiet("devtmpfs", "/dev", "devtmpfs");
    mount_quiet("tmpfs", "/tmp", "tmpfs");
    /* The arm64 MTE selftests create their temporary files under /dev/shm. */
    mkdir("/dev/shm", 01777);

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_alarm;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGALRM, &sa, NULL);

    printf("GUEST-START init pid=%d\n", (int)getpid());
    print_file("/proc/version");
    print_file("/proc/cpuinfo");
    fflush(stdout);

    fp = fopen("/tests.list", "r");
    if (fp == NULL) {
        printf("init: cannot open /tests.list: %s\n", strerror(errno));
        fflush(stdout);
        sync();
        reboot(RB_POWER_OFF);
        return 1;
    }

    while (fgets(line, sizeof(line), fp) != NULL) {
        char label[128];
        char path[256];
        int timeout = 300;
        char *nl;
        int status = 0;
        int exit_code, term_sig;
        pid_t pid;

        nl = strchr(line, '\n');
        if (nl != NULL)
            *nl = '\0';
        if (line[0] == '#' || line[0] == '\0')
            continue;
        if (sscanf(line, "%127s %255s %d", label, path, &timeout) < 2)
            continue;

        printf("RUN %s %s\n", label, path);
        fflush(stdout);

        pid = fork();
        if (pid < 0) {
            printf("RESULT %s exit=-1 sig=0 spawn-failed\n", label);
            failures++;
            total++;
            continue;
        }
        if (pid == 0) {
            int fd = open("/dev/console", O_WRONLY);
            if (fd >= 0) {
                dup2(fd, STDOUT_FILENO);
                dup2(fd, STDERR_FILENO);
                if (fd > 2)
                    close(fd);
            }
            execl(path, path, (char *)NULL);
            _exit(127);
        }
        child_pid = pid;
        alarm((unsigned int)(timeout > 0 ? timeout : 300));
        pid_t waited;
        while ((waited = waitpid(pid, &status, 0)) < 0 && errno == EINTR)
            ;
        alarm(0);
        child_pid = -1;

        if (waited != pid) {
            printf("RESULT %s exit=-1 sig=0 wait-failed errno=%d\n", label, errno);
            fflush(stdout);
            failures++;
            total++;
            continue;
        }
        if (WIFEXITED(status)) {
            exit_code = WEXITSTATUS(status);
            term_sig = 0;
        } else if (WIFSIGNALED(status)) {
            exit_code = -1;
            term_sig = WTERMSIG(status);
        } else {
            exit_code = -1;
            term_sig = 0;
        }
        total++;
        if (exit_code != 0)
            failures++;
        printf("RESULT %s exit=%d sig=%d\n", label, exit_code, term_sig);
        fflush(stdout);
    }
    fclose(fp);

    printf("GUEST-DONE tests=%d nonzero=%d\n", total, failures);
    fflush(stdout);
    sync();
    if (access("/hold", F_OK) == 0) {
        /* The benchmark harness reads host counters and stops the VMM. */
        for (;;)
            pause();
    }
    /* Power off so qemu-system-aarch64 exits from a guest request. */
    reboot(RB_POWER_OFF);
    for (;;)
        pause();
    return 0;
}
