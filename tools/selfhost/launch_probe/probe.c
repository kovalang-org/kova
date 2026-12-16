// Taken by a constructor, before the runtime's start-up changes signals and descriptors.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#endif

extern char **environ;

static char report[16384];
static size_t used;

static void put(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void put(const char *format, ...) {
    va_list args;
    va_start(args, format);
    const int n = vsnprintf(report + used, sizeof report - used, format, args);
    va_end(args);
    if (n > 0) used += (size_t)n < sizeof report - used ? (size_t)n : sizeof report - used - 1;
}

static const char *kind(mode_t mode) {
    switch (mode & S_IFMT) {
        case S_IFREG: return "file";
        case S_IFDIR: return "dir";
        case S_IFCHR: return "char";
        case S_IFIFO: return "fifo";
        case S_IFSOCK: return "socket";
        default: return "other";
    }
}

__attribute__((constructor)) static void probe_take(int argc, char **argv) {
    for (int i = 0; i < argc; i++) put("argv[%d] %s\n", i, argv[i]);
    struct stat null_dev;
    const bool have_null = stat("/dev/null", &null_dev) == 0;
    for (int fd = 0; fd < 1024; fd++) {
        const int flags = fcntl(fd, F_GETFD);
        if (flags < 0) continue;
        struct stat st;
        const bool known = fstat(fd, &st) == 0;
        const bool is_null = known && have_null && S_ISCHR(st.st_mode) && st.st_rdev == null_dev.st_rdev;
        put("fd %d %s%s%s\n", fd, known ? kind(st.st_mode) : "?", is_null ? " null" : "",
            (flags & FD_CLOEXEC) ? " cloexec" : "");
    }
    sigset_t blocked;
    sigprocmask(SIG_SETMASK, NULL, &blocked);
    for (int sig = 1; sig < 32; sig++) {
        struct sigaction action;
        if (sigaction(sig, NULL, &action) != 0) continue;
        const char *how = action.sa_handler == SIG_IGN ? "ignored" : action.sa_handler == SIG_DFL ? NULL : "handled";
        const bool held = sigismember(&blocked, sig) == 1;
        if (how != NULL || held) put("signal %d%s%s%s\n", sig, how ? " " : "", how ? how : "", held ? " blocked" : "");
    }
    struct rlimit limit;
    if (getrlimit(RLIMIT_CORE, &limit) == 0) put("core %llu\n", (unsigned long long)limit.rlim_cur);
    if (getrlimit(RLIMIT_NOFILE, &limit) == 0) put("nofile %llu\n", (unsigned long long)limit.rlim_cur);
#ifdef __linux__
    int death = 0;
    if (prctl(PR_GET_PDEATHSIG, &death) == 0) put("death signal %d\n", death);
#endif
    put("own group %d\n", getpgrp() == getpid());
    for (char **e = environ; *e != NULL; e++)
        if (strncmp(*e, "KOVA_", 5) == 0 || strncmp(*e, "PROBE_", 6) == 0) put("env %s\n", *e);
}

void probe_report(void) {
    fwrite(report, 1, used, stdout);
    fflush(stdout);
}

void probe_die(int32_t sig) {
    signal(sig, SIG_DFL);
    sigset_t only;
    sigemptyset(&only);
    sigaddset(&only, sig);
    sigprocmask(SIG_UNBLOCK, &only, NULL);
    raise(sig);
    _exit(126);
}

void probe_pause(void) {
    static const char line[] = "pausing\n";
    if (write(1, line, sizeof line - 1) < 0) _exit(127);
    for (;;) pause();
}
