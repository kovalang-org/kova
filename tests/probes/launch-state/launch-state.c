// Observe the launch boundary at kova_start's read of SIGPIPE's action, before the
// runtime intentionally changes SIGPIPE and SIGCHLD for the program's own I/O.
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>

static void check(int ok, const char *what) {
    if (ok) return;
    dprintf(STDERR_FILENO, "launch probe failed: %s\n", what);
    _exit(93);
}

static int is_user_program(void) {
    char buf[4096];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
    if (n < 0) return 0;
    buf[n] = 0;
    const char *name = strrchr(buf, '/');
    if (name && (!strcmp(name, "/launch_probe") || !strcmp(name, "/tests"))) return 1;

    int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    n = read(fd, buf, sizeof buf);
    close(fd);
    static const char helper[] = "kova:exec-helper";
    return n >= (ssize_t)sizeof helper && !memcmp(buf, helper, sizeof helper);
}

static void check_fds(void) {
    const int low = atoi(getenv("PROBE_FD_LOW"));
    const int high = atoi(getenv("PROBE_FD_HIGH"));
    DIR *dir = opendir("/proc/self/fd");
    check(dir != NULL, "open /proc/self/fd");
    unsigned seen = 0;
    for (struct dirent *e; (e = readdir(dir));) {
        char *end;
        long fd = strtol(e->d_name, &end, 10);
        if (*end || fd == dirfd(dir)) continue;
        if (fd >= 0 && fd <= 2) seen |= 1u << fd;
        else if (fd == low) seen |= 8;
        else if (fd == high) seen |= 16;
        else {
            char path[64], target[4096];
            snprintf(path, sizeof path, "/proc/self/fd/%ld", fd);
            ssize_t n = readlink(path, target, sizeof target - 1);
            if (n >= 0) target[n] = 0;
            dprintf(STDERR_FILENO, "unexpected fd %ld: %s\n", fd, n < 0 ? "?" : target);
            _exit(93);
        }
    }
    closedir(dir);
    check(seen == 31, "missing inherited fd");
    for (int i = 0; i < 2; i++) {
        char path[64], target[4096];
        snprintf(path, sizeof path, "/proc/self/fd/%d", i == 0 ? low : high);
        ssize_t n = readlink(path, target, sizeof target - 1);
        check(n >= 0, "read inherited fd target");
        target[n] = 0;
        check(!strcmp(target, getenv(i == 0 ? "PROBE_FILE_LOW" : "PROBE_FILE_HIGH")),
              "inherited fd was replaced");
    }
}

int sigaction(int sig, const struct sigaction *restrict act, struct sigaction *restrict old) {
    static int (*next)(int, const struct sigaction *restrict, struct sigaction *restrict);
    if (!next) next = dlsym(RTLD_NEXT, "sigaction");
    const char *mask = getenv("PROBE_SIGNALS");
    if (sig == SIGPIPE && act == NULL && mask && is_user_program()) {
        const int signals[] = {SIGPIPE, SIGIO, SIGCHLD, SIGXFSZ};
        const char *const names[] = {"SIGPIPE", "SIGIO", "SIGCHLD", "SIGXFSZ"};
        for (unsigned i = 0; i < sizeof signals / sizeof *signals; i++) {
            struct sigaction action;
            check(next(signals[i], NULL, &action) == 0, names[i]);
            check(action.sa_handler == ((atoi(mask) & (1 << i)) ? SIG_IGN : SIG_DFL), names[i]);
        }
        if (getenv("PROBE_BLOCKED")) {
            sigset_t blocked;
            check(sigprocmask(SIG_BLOCK, NULL, &blocked) == 0, "read blocked mask");
            for (unsigned i = 0; i < sizeof signals / sizeof *signals; i++)
                check(sigismember(&blocked, signals[i]) == 1, names[i]);
            check(sigismember(&blocked, SIGUSR1) == 1, "blocked SIGUSR1");
            check(sigismember(&blocked, SIGUSR2) == 0, "unblocked SIGUSR2");
        }
        if (getenv("PROBE_FD_LOW")) check_fds();
        const char *dumpable = getenv("PROBE_DUMPABLE");
        if (dumpable) check(prctl(PR_GET_DUMPABLE, 0L, 0L, 0L, 0L) == atoi(dumpable), "dumpability");
        if (getenv("PROBE_ABORT")) abort();
        // Passes hidden by kova test's capture still have to reach this hook:
        // the Python driver also runs with a deliberate nonzero child status.
        if (getenv("PROBE_EXIT")) _exit(37);
    }
    return next(sig, act, old);
}
