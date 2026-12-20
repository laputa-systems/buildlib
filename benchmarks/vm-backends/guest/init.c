/*
 * Minimal PID 1 for the VM backend benchmark.
 *
 * Mounts proc/sys/dev, prints an explicit reusable barrier marker
 * (BENCH_READY) before running any workload, and blocks reading one command
 * line from the serial console. The harness snapshots the guest at this
 * barrier; on cold boot and on restore it sends `RUN <workload>` after the
 * barrier is reached (or resumed). PID 1 then runs the selected validated
 * workload as its child, prints RESULT and GUEST-DONE, and either pauses
 * when /hold exists so the harness can sample host counters, or powers off.
 *
 * No shell is present in the initramfs: the console command is the whole
 * control surface.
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

static int read_line(int fd, char *out, size_t cap)
{
    size_t used = 0;
    while (used + 1 < cap) {
        char ch;
        ssize_t n = read(fd, &ch, 1);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            break;
        if (ch == '\r')
            continue;
        if (ch == '\n')
            break;
        out[used++] = ch;
    }
    out[used] = '\0';
    return (int)used;
}

static int run_child(const char *workload, int timeout)
{
    int status = 0;
    int exit_code, term_sig;
    pid_t pid = fork();
    if (pid < 0) {
        printf("RESULT %s exit=-1 sig=0 spawn-failed\n", workload);
        fflush(stdout);
        return 1;
    }
    if (pid == 0) {
        int fd = open("/dev/console", O_WRONLY);
        if (fd >= 0) {
            dup2(fd, STDOUT_FILENO);
            dup2(fd, STDERR_FILENO);
            if (fd > 2)
                close(fd);
        }
        execl("/bin/workload", "/bin/workload", workload, (char *)NULL);
        _exit(127);
    }
    child_pid = pid;
    alarm((unsigned int)(timeout > 0 ? timeout : 120));
    pid_t waited;
    while ((waited = waitpid(pid, &status, 0)) < 0 && errno == EINTR)
        ;
    alarm(0);
    child_pid = -1;
    if (waited != pid) {
        printf("RESULT %s exit=-1 sig=0 wait-failed errno=%d\n", workload, errno);
        fflush(stdout);
        return 1;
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
    printf("RESULT %s exit=%d sig=%d\n", workload, exit_code, term_sig);
    fflush(stdout);
    return exit_code == 0 ? 0 : 1;
}

int main(void)
{
    struct sigaction sa;
    char line[256];
    char workload[128];
    int failures = 0;
    int console;

    mkdir("/proc", 0555);
    mkdir("/sys", 0555);
    mkdir("/dev", 0755);
    mkdir("/tmp", 01777);
    mount_quiet("proc", "/proc", "proc");
    mount_quiet("sysfs", "/sys", "sysfs");
    mount_quiet("devtmpfs", "/dev", "devtmpfs");
    mount_quiet("tmpfs", "/tmp", "tmpfs");
    mkdir("/dev/shm", 01777);

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_alarm;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGALRM, &sa, NULL);

    console = open("/dev/console", O_RDWR);
    if (console < 0)
        console = STDIN_FILENO;

    printf("GUEST-START init pid=%d\n", (int)getpid());
    print_file("/proc/version");
    print_file("/proc/cpuinfo");
    fflush(stdout);

    /* Reusable readiness barrier: printed before any workload-specific execution. */
    printf("BENCH_READY\n");
    fflush(stdout);

    if (read_line(console, line, sizeof(line)) <= 0) {
        printf("BENCH_WORK_BAD id=dispatch reason=no-command\n");
        printf("RESULT dispatch exit=-1 sig=0\n");
        printf("GUEST-DONE tests=1 nonzero=1\n");
        fflush(stdout);
    } else {
        char *cmd = line;
        while (*cmd == ' ' || *cmd == '\t')
            cmd++;
        if (strncmp(cmd, "RUN ", 4) == 0)
            cmd += 4;
        else if (strncmp(cmd, "RUN\t", 4) == 0)
            cmd += 4;
        while (*cmd == ' ' || *cmd == '\t')
            cmd++;
        size_t used = 0;
        while (*cmd != '\0' && *cmd != ' ' && *cmd != '\t' && used + 1 < sizeof(workload))
            workload[used++] = *cmd++;
        workload[used] = '\0';
        if (used == 0) {
            printf("BENCH_WORK_BAD id=dispatch reason=empty-command\n");
            printf("RESULT dispatch exit=-1 sig=0\n");
            printf("GUEST-DONE tests=1 nonzero=1\n");
            fflush(stdout);
        } else {
            printf("RUN %s\n", workload);
            fflush(stdout);
            failures = run_child(workload, 120);
            printf("GUEST-DONE tests=1 nonzero=%d\n", failures);
            fflush(stdout);
        }
    }

    sync();
    if (access("/hold", F_OK) == 0) {
        /* The benchmark harness reads host counters and stops the VMM. */
        for (;;)
            pause();
    }
    reboot(RB_POWER_OFF);
    for (;;)
        pause();
    return 0;
}
