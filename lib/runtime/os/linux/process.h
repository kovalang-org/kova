#include <sys/wait.h>

static int kova_process_pipe(int ends[2]);

// Walk the child's own descriptor table, not a snapshot taken before the fork:
// another app thread can open a descriptor at any time. No opendir or malloc.
static int kova_linux_close_others(int report) {
    const int dir = syscall(SYS_openat, AT_FDCWD, "/proc/self/fd", O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    if (dir < 0) return -1;
    for (;;) {
        _Alignas(struct dirent) char buf[2048];
        const long n = syscall(SYS_getdents64, dir, buf, sizeof buf);
        if (n <= 0) return (int)n;
        for (long i = 0; i < n;) {
            const struct dirent *entry = (const void *)(buf + i);
            i += entry->d_reclen;
            int fd = 0;
            for (const char *p = entry->d_name; *p >= '0' && *p <= '9'; p++) fd = fd * 10 + (*p - '0');
            if (fd > 2 && fd != dir && fd != report) syscall(SYS_close, fd);
        }
    }
}

// No app handler may run in the child. Keep ignored signals ignored, as exec does.
// The kernel's action on both 64-bit targets has the handler first, unlike Bionic's.
static int kova_linux_reset_signals(void) {
    struct action {
        void (*handler)(int);
        unsigned long flags, restorer, mask;
    } old, reset = {0};
    for (int sig = 1; sig < NSIG; sig++) {
        if (sig == SIGKILL || sig == SIGSTOP) continue;
        if (syscall(SYS_rt_sigaction, sig, NULL, &old, sizeof old.mask) < 0) return -1;
        if (old.handler != SIG_DFL && old.handler != SIG_IGN &&
            syscall(SYS_rt_sigaction, sig, &reset, NULL, sizeof reset.mask) < 0) return -1;
    }
    const unsigned long none = 0;
    return (int)syscall(SYS_rt_sigprocmask, SIG_SETMASK, &none, NULL, sizeof none);
}

static void kova_linux_exec(const char *path, char **argv, char **env, const char *cwd, bool own_group, const int from[3], int report) {
    if (own_group && syscall(SYS_setpgid, 0, 0) < 0) return;
    if (cwd && syscall(SYS_chdir, cwd) < 0) return;
    // Save crossed descriptors before overwriting any of them.
    int src[3];
    for (int i = 0; i < 3; i++) {
        src[i] = from[i];
        if (src[i] >= 0 && src[i] < 3 && src[i] != i) {
            src[i] = syscall(SYS_fcntl, src[i], F_DUPFD_CLOEXEC, 3);
            if (src[i] < 0) return;
        }
    }
    for (int i = 0; i < 3; i++) {
        int fd = src[i];
        if (fd == -1) {
            fd = syscall(SYS_openat, AT_FDCWD, "/dev/null", i == 0 ? O_RDONLY : O_WRONLY, 0);
            if (fd < 0) return;
        } else if (fd == -2) fd = 1;
        if (fd != i && syscall(SYS_dup3, fd, i, 0) < 0) return;
        if (src[i] == -1 && fd != i) syscall(SYS_close, fd);
    }
    if (kova_linux_close_others(report) < 0 || kova_linux_reset_signals() < 0) return;
    syscall(SYS_execve, path, argv, env);
}

// Bionic's posix_spawn has no chdir before API 34 and reports a failed exec as
// exit 127. Instead, send errno back through a pipe that exec closes on success.
// Fork without sharing memory or running the host's atfork callbacks. Block even
// the signals reserved by ART and Bionic, and use only system calls in the child:
// libc's locks, descriptor tracking and cached thread id still belong to the parent.
KOVA_SYS int kova_sys_spawn(pid_t *pid, const char *path, char **argv, char **env, const char *cwd, bool own_group, const int from[3]) {
    int pipe[2];
    if (kova_process_pipe(pipe) < 0) return errno;
    unsigned long mask, all = ~0UL;
    int error;
    if (syscall(SYS_rt_sigprocmask, SIG_SETMASK, &all, &mask, sizeof mask) < 0) {
        error = errno;
        close(pipe[0]);
        close(pipe[1]);
        return error;
    }
    *pid = syscall(SYS_clone, SIGCHLD, NULL, NULL, NULL, NULL);
    if (*pid == 0) {
        syscall(SYS_close, pipe[0]);
        kova_linux_exec(path, argv, env, cwd, own_group, from, pipe[1]);
        error = errno;
        while (syscall(SYS_write, pipe[1], &error, sizeof error) < 0 && errno == EINTR) {}
        syscall(SYS_exit, 127);
        __builtin_unreachable();
    }
    error = errno;
    close(pipe[1]);
    syscall(SYS_rt_sigprocmask, SIG_SETMASK, &mask, NULL, sizeof mask);
    if (*pid > 0) {
        ssize_t n;
        do n = read(pipe[0], &error, sizeof error); while (n < 0 && errno == EINTR);
        if (n == 0) error = 0;
        else {
            if (n < 0) {
                error = errno;
                kill(*pid, SIGKILL);
            }
            while (waitpid(*pid, NULL, 0) < 0 && errno == EINTR) {}
        }
    }
    close(pipe[0]);
    return error;
}
