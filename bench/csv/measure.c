// Time just the command, including startup, also when run inside a container.
#define _GNU_SOURCE
#include <err.h>
#include <linux/perf_event.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

int main(int argc, char **argv) {
    if (argc < 2) errx(1, "usage: measure PROGRAM [ARGS...]");
    pid_t child = fork();
    if (child < 0) err(1, "fork");
    if (!child) {
        raise(SIGSTOP);
        execvp(argv[1], argv + 1);
        err(1, "%s", argv[1]);
    }
    int status;
    if (waitpid(child, &status, WUNTRACED) < 0 || !WIFSTOPPED(status)) return 1;
    struct perf_event_attr event = {
        .type = PERF_TYPE_HARDWARE, .size = sizeof event,
        .config = PERF_COUNT_HW_INSTRUCTIONS, .disabled = 1, .enable_on_exec = 1,
        .inherit = 1, .exclude_kernel = 1, .exclude_hv = 1,
    };
    int fd = syscall(SYS_perf_event_open, &event, child, -1, -1, 0);
    if (fd < 0) {
        kill(child, SIGKILL);
        err(1, "perf_event_open");
    }
    struct rusage usage;
    double start = now();
    if (kill(child, SIGCONT) || wait4(child, &status, 0, &usage) < 0) err(1, "wait");
    double wall = now() - start;
    if (!WIFEXITED(status) || WEXITSTATUS(status)) errx(1, "command status %d", status);
    unsigned long long instructions;
    if (read(fd, &instructions, sizeof instructions) != sizeof instructions) err(1, "counter");
    double cpu = usage.ru_utime.tv_sec + usage.ru_stime.tv_sec +
                 (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) * 1e-6;
    printf("%.6f %.6f %ld %llu\n", cpu, wall, usage.ru_maxrss, instructions);
}
