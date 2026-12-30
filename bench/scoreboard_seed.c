/* Supply repeatable startup entropy to scoreboard programs without editing their ELFs.
 * Linux x86-64 only. The parent detaches before the measured workload. */
#define _GNU_SOURCE
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/random.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void die(const char *message) {
    perror(message);
    exit(111);
}

static long trace(enum __ptrace_request request, pid_t pid, uintptr_t address, uintptr_t data) {
    errno = 0;
    long result = ptrace(request, pid, (void *)address, (void *)data);
    if (result == -1 && errno) die("seed launcher ptrace");
    return result;
}

static int wait_for(pid_t pid) {
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) die("seed launcher waitpid");
    return status;
}

static int outcome(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 111;
}

/* Oracle runs only: a short-lived thread may exit between observations. */
static int observe_threads(pid_t child, unsigned *peak) {
    char path[64], line[256];
    snprintf(path, sizeof path, "/proc/%ld/status", (long)child);
    for (;;) {
        int status;
        pid_t done = waitpid(child, &status, WNOHANG);
        if (done == child) return status;
        if (done < 0 && errno != EINTR) die("seed launcher waitpid");
        FILE *file = fopen(path, "r");
        if (file) {
            while (fgets(line, sizeof line, file)) {
                unsigned threads;
                if (sscanf(line, "Threads: %u", &threads) == 1) {
                    if (threads > *peak) *peak = threads;
                    break;
                }
            }
            fclose(file);
        }
        usleep(2000);
    }
}

static void log_number(const char *path, uint64_t number) {
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0 || dprintf(fd, "%llu\n", (unsigned long long)number) < 0 || close(fd))
        die("seed launcher measurement log");
}

static long long micros(struct timeval t) {
    return t.tv_sec * 1000000LL + t.tv_usec;
}

static uint64_t monotonic_ns(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) die("seed launcher clock");
    return (uint64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

static void replace(pid_t pid, uintptr_t address, const unsigned char *bytes, size_t size, const char *log) {
    /* getentropy's stack buffer need not be word aligned. POKEDATA writes
       exactly these 8-byte chunks on x86-64, adjacent bytes stay untouched. */
    unsigned char verify[16];
    for (size_t i = 0; i < size; i += 8) {
        uintptr_t word;
        memcpy(&word, bytes + i, 8);
        trace(PTRACE_POKEDATA, pid, address + i, word);
        long readback = trace(PTRACE_PEEKDATA, pid, address + i, 0);
        memcpy(verify + i, &readback, 8);
    }
    if (memcmp(verify, bytes, size)) die("seed launcher readback mismatch");
    int fd = open(log, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0 || write(fd, verify, size) != (ssize_t)size || close(fd)) die("seed launcher log");
}

static uintptr_t aux_random(pid_t pid, uintptr_t sp) {
    long argc = trace(PTRACE_PEEKDATA, pid, sp, 0);
    if (argc < 1 || argc > 4096) die("seed launcher argc");
    uintptr_t slot = sp + (argc + 2) * 8;
    /* Skip envp up to its terminator, then scan auxiliary vector pairs. */
    while (trace(PTRACE_PEEKDATA, pid, slot, 0)) slot += 8;
    for (slot += 8;; slot += 16) {
        long tag = trace(PTRACE_PEEKDATA, pid, slot, 0);
        if (tag == AT_RANDOM) return trace(PTRACE_PEEKDATA, pid, slot + 8, 0);
        if (tag == AT_NULL) die("seed launcher: AT_RANDOM absent");
    }
}

int main(int argc, char **argv) {
    if (argc < 5 || (strlen(argv[2]) != 16 && strlen(argv[2]) != 32)) return 111;
    int aux = !strcmp(argv[1], "aux"), none = !strcmp(argv[1], "none");
    size_t size = strlen(argv[2]) / 2;
    if (!none && (aux ? size != 16 : (strcmp(argv[1], "getrandom8") || size != 8))) return 111;
    unsigned char seed[16];
    for (size_t i = 0; i < size; ++i) {
        char hex[] = {argv[2][2*i], argv[2][2*i+1], '\0'};
        char *end;
        seed[i] = strtoul(hex, &end, 16);
        if (*end) return 111;
    }
    const char *usage_log = getenv("SCORE_USAGE_LOG");
    uint64_t start = usage_log ? monotonic_ns() : 0;
    pid_t child = fork();
    if (child < 0) die("seed launcher fork");
    if (!child) {
        const char *preload = getenv("SCORE_PRELOAD");
        if (preload && (setenv("LD_PRELOAD", preload, 1) || unsetenv("SCORE_PRELOAD")))
            die("seed launcher preload");
        trace(PTRACE_TRACEME, 0, 0, 0);
        execv(argv[4], argv + 4);
        die("seed launcher exec");
    }
    int status = wait_for(child);
    if (!WIFSTOPPED(status) || WSTOPSIG(status) != SIGTRAP) return 111;
    trace(PTRACE_SETOPTIONS, child, 0, PTRACE_O_TRACESYSGOOD | PTRACE_O_EXITKILL);
    struct user_regs_struct regs;
    if (aux) {
        trace(PTRACE_GETREGS, child, 0, (uintptr_t)&regs);
        replace(child, aux_random(child, regs.rsp), seed, size, argv[3]);
    } else if (!none) {
        /* The first successful 8-byte draw at startup seeds the hash. Kova
           tries GRND_NONBLOCK first; its blocking retry, older binaries and
           matched C's musl getentropy use flags 0. */
        uintptr_t buffer = 0;
        unsigned signal = 0;
        for (;;) {
            trace(PTRACE_SYSCALL, child, 0, signal);
            status = wait_for(child);
            if (!WIFSTOPPED(status)) {
                fputs("seed launcher: required entropy read not seen\n", stderr);
                return 111;
            }
            signal = WSTOPSIG(status);
            if (signal != (SIGTRAP | 128)) continue;
            signal = 0;
            struct __ptrace_syscall_info call;
            trace(PTRACE_GET_SYSCALL_INFO, child, sizeof call, (uintptr_t)&call);
            if (call.op == PTRACE_SYSCALL_INFO_ENTRY && call.entry.nr == SYS_getrandom &&
                call.entry.args[1] == size && (call.entry.args[2] == 0 || call.entry.args[2] == GRND_NONBLOCK)) {
                buffer = call.entry.args[0];
            } else if (call.op == PTRACE_SYSCALL_INFO_EXIT && buffer) {
                if (call.exit.is_error) {
                    buffer = 0;
                    continue;
                }
                if (call.exit.rval != (long)size) die("seed launcher: short entropy read");
                replace(child, buffer, seed, size, argv[3]);
                break;
            }
        }
    }
    trace(PTRACE_DETACH, child, 0, 0);
    const char *threads_log = getenv("SCORE_THREADS_LOG");
    if (threads_log) {
        unsigned peak = 1;
        int result = outcome(observe_threads(child, &peak));
        if (!result) log_number(threads_log, peak);
        return result;
    }
    /* wait4 charges reaped descendants (C compiler, linker) to the driver. Read
       the driver's own process clock before reaping it when requested. */
    const char *cpu_log = getenv("SCORE_PROCESS_LOG");
    if (cpu_log) {
        siginfo_t info;
        clockid_t clock;
        struct timespec cpu;
        if (clock_getcpuclockid(child, &clock)) die("seed launcher process clock");
        while (waitid(P_PID, child, &info, WEXITED | WNOWAIT) < 0)
            if (errno != EINTR) die("seed launcher waitid");
        if (clock_gettime(clock, &cpu)) die("seed launcher process CPU");
        log_number(cpu_log, (uint64_t)cpu.tv_sec * 1000000 + cpu.tv_nsec / 1000);
    }
    struct rusage usage;
    while (wait4(child, &status, 0, &usage) < 0) if (errno != EINTR) die("seed launcher wait4");
    if (cpu_log) {
        int fd = open(cpu_log, O_WRONLY | O_APPEND | O_CLOEXEC);
        if (fd < 0 || dprintf(fd, "%ld %ld %ld %ld\n", usage.ru_minflt, usage.ru_majflt,
                              usage.ru_nvcsw, usage.ru_nivcsw) < 0 || close(fd))
            die("seed launcher process counters");
    }
    int result = outcome(status);
    if (!result && usage_log) {
        uint64_t wall = monotonic_ns() - start;
        int fd = open(usage_log, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd < 0 || dprintf(fd, "%llu %lld %lld %ld\n", (unsigned long long)wall,
                              micros(usage.ru_utime), micros(usage.ru_stime), usage.ru_maxrss) < 0 || close(fd))
            die("seed launcher usage log");
    }
    return result;
}
