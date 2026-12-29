// A small parent keeps Python's resident set out of Linux's child high-water mark.
#include <err.h>
#include <linux/perf_event.h>
#include <sys/syscall.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static long long now(clockid_t clock) {
    struct timespec t;
    if (clock_gettime(clock, &t)) err(1, "clock_gettime");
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
    // Slow-starting runtimes bracket the loop with two request/reply bytes.
    int warm = !strcmp(argv[1], "warm"), pair[2];
    if (warm && socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) err(1, "socketpair");
    pid_t pid = fork();
    if (pid < 0) return 1;
    if (!pid) {
        if (warm) {
            close(pair[0]);
            if (dup2(pair[1], 0) < 0 || dup2(pair[1], 1) < 0) err(1, "dup2");
            close(pair[1]);
            argv++;
        }
        raise(SIGSTOP);
        execv(argv[1], argv + 1);
        _exit(127);
    }
    struct rusage usage;
    int status;
    if (waitpid(pid, &status, WUNTRACED) < 0 || !WIFSTOPPED(status)) return 1;
    int cycles = counter(pid, PERF_COUNT_HW_CPU_CYCLES);
    int instructions = counter(pid, PERF_COUNT_HW_INSTRUCTIONS);
    long long start = now(CLOCK_MONOTONIC);
    if (kill(pid, SIGCONT)) return 1;
    if (warm) {
        close(pair[1]);
        clockid_t clock;
        if (clock_getcpuclockid(pid, &clock)) return 1;
        long long cpu[2], wall[2];
        unsigned long long cyc[2], ins[2];
        for (int i = 0; i < 2; ++i) {
            char mark;
            if (read(pair[0], &mark, 1) != 1 || mark != '.') return 1;
            wall[i] = now(CLOCK_MONOTONIC);
            cpu[i] = now(clock);
            cyc[i] = value(cycles);
            ins[i] = value(instructions);
            if (write(pair[0], ".", 1) != 1) return 1;
        }
        if (wait4(pid, &status, 0, &usage) != pid || status != 0) return 1;
        printf("%lld %lld %ld %llu %llu %ld %lld %lld\n", (cpu[1]-cpu[0])/1000,
               wall[1]-wall[0], usage.ru_maxrss, cyc[1]-cyc[0], ins[1]-ins[0], usage.ru_nivcsw,
               cpu[0]/1000, wall[0]-start);
        return 0;
    }
    if (wait4(pid, &status, 0, &usage) != pid || status != 0) return 1;
    long long elapsed = now(CLOCK_MONOTONIC) - start;
    printf("%ld %lld %ld %llu %llu %ld\n", micros(usage.ru_utime) + micros(usage.ru_stime),
           elapsed, usage.ru_maxrss, value(cycles), value(instructions), usage.ru_nivcsw);
}
