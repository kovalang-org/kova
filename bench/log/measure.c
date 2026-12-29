// A small parent keeps Python's resident set out of Linux's child high-water mark.
#include <err.h>
#include <linux/perf_event.h>
#include <sys/syscall.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static long long now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static long micros(struct timeval t) { return t.tv_sec * 1000000 + t.tv_usec; }

static int counter(pid_t pid, int event) {
    struct perf_event_attr attr = {
        .type = PERF_TYPE_HARDWARE, .size = sizeof attr, .config = event,
        .disabled = 1, .enable_on_exec = 1, .inherit = 1, .exclude_kernel = 1, .exclude_hv = 1,
    };
    int fd = syscall(SYS_perf_event_open, &attr, pid, -1, -1, 0);
    if (fd < 0) {
        kill(pid, SIGKILL);
        err(1, "perf_event_open");
    }
    return fd;
}

static unsigned long long value(int fd) {
    unsigned long long count;
    if (read(fd, &count, sizeof count) != sizeof count) err(1, "counter");
    return count;
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "write")) {
        // One preformatted record, approximately the size of a JSON line.
        char line[110];
        memset(line, 'x', sizeof line);
        line[sizeof line - 1] = '\n';
        for (int n = atoi(argv[2]); n; --n)
            if (write(2, line, sizeof line) != sizeof line) return 1;
        return 0;
    }
    pid_t pid = fork();
    if (pid < 0) return 1;
    if (!pid) {
        raise(SIGSTOP);
        execv(argv[1], argv + 1);
        _exit(127);
    }
    struct rusage usage;
    int status;
    if (waitpid(pid, &status, WUNTRACED) < 0 || !WIFSTOPPED(status)) return 1;
    int cycles = counter(pid, PERF_COUNT_HW_CPU_CYCLES);
    int instructions = counter(pid, PERF_COUNT_HW_INSTRUCTIONS);
    long long start = now();
    if (kill(pid, SIGCONT) || wait4(pid, &status, 0, &usage) != pid || status != 0) return 1;
    long long elapsed = now() - start;
    printf("%ld %lld %ld %llu %llu %ld\n", micros(usage.ru_utime) + micros(usage.ru_stime),
           elapsed, usage.ru_maxrss, value(cycles), value(instructions), usage.ru_nivcsw);
}
