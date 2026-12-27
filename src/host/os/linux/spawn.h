// A tool started under observation, and what any child inherits.

static int inherit_fd(int from, int to) {
    if (from != to) return dup2(from, to) < 0 ? errno : 0;
    int flags = syscall(SYS_fcntl, from, F_GETFD);
    if (flags < 0 || syscall(SYS_fcntl, from, F_SETFD, flags & ~FD_CLOEXEC) < 0) return errno;
    return 0;
}

// As in posix_spawn, only the caller sleeps. The launcher has its own
// stack, descriptors, signal dispositions and cwd. Until exec it shares
// the caller's memory (including TLS), so use only signal-safe operations.
static int launch_tool(void *arg) {
    struct launcher *l = arg;
    int err;
    // libc hides its thread signals from sigaction and pthread_sigmask.
    // No inherited handler may run on shared memory, even for those signals.
    // Linux x86-64 and arm64 use a 64-bit kernel signal set.
    struct kernel_action {
        void (*handler)(int);
        unsigned long flags;
        void (*restorer)(void);
        uint64_t mask;
    } old, reset = {0};
    for (int sig = 1; sig < NSIG; sig++) {
        if (sig == SIGKILL || sig == SIGSTOP) continue;
        if (syscall(SYS_rt_sigaction, sig, NULL, &old, sizeof old.mask) < 0 ||
            (old.handler != SIG_IGN && old.handler != SIG_DFL &&
             syscall(SYS_rt_sigaction, sig, &reset, NULL, sizeof reset.mask) < 0)) {
            err = errno;
            goto failed;
        }
    }
    if (l->group && setpgid(0, 0) != 0) {
        err = errno;
        goto failed;
    }
    if (l->cwd != NULL && chdir(l->cwd) < 0) {
        err = errno;
        goto failed;
    }
    for (size_t i = 0; i < l->keep_len; i++) {
        if ((err = inherit_fd(l->keep[i], l->keep[i])) != 0) goto failed;
    }
    for (size_t i = 0; i < l->stdio_len && i < 3; i++) {
        int from = l->stdio[i];
        if (from == -1) continue;
        if (from == -3) {
            from = syscall(SYS_openat, AT_FDCWD, "/dev/null", O_RDWR, 0);
            if (from < 0) {
                err = errno;
                goto failed;
            }
        }
        err = inherit_fd(from, (int)i);
        if (l->stdio[i] == -3 && from != (int)i) syscall(SYS_close, from);
        if (err != 0) goto failed;
    }
    if (sigprocmask(SIG_SETMASK, &kovac_host_start_mask, NULL) == 0) {
        err = kovac_host_trace_stop(l->trace);
        if (err != 0) goto failed;
        execve(l->exe, l->argv, l->envp);
    }
    err = errno;
failed:
    l->error = err;
    return 127;
}

// Don't copy the compiler's page tables for every observed tool. CLONE_VFORK
// keeps the prepared arguments and error slot live until exec or exit.
static int launch_stopped(struct launcher *l, int32_t *pid) {
    if (strchr(l->exe, '/') == NULL) return EINVAL;
    const size_t room = 65536;
    char *stack = mmap(NULL, room, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED) return errno;
    uint64_t blocked = UINT64_MAX, previous;
    int err = 0;
    if (syscall(SYS_rt_sigprocmask, SIG_BLOCK, &blocked, &previous, sizeof blocked) < 0) {
        err = errno;
    } else {
        // The child also borrows errno. Avoid libc cancellation points in
        // its descriptor setup and restore our TLS before unblocking signals.
        int saved = errno;
        *pid = clone(launch_tool, stack + room, CLONE_VM | CLONE_VFORK | SIGCHLD, l);
        if (*pid < 0) err = errno;
        errno = saved;
        syscall(SYS_rt_sigprocmask, SIG_SETMASK, &previous, NULL, sizeof previous);
    }
    munmap(stack, room);
    return err;
}

static int kovac_host_inherit(posix_spawn_file_actions_t *actions, const int32_t *stdio, size_t stdio_len, short *spawn_flags) {
    // Nothing: Linux opens a descriptor close-on-exec in one step, so no child gets one by chance.
    (void)actions;
    (void)stdio;
    (void)stdio_len;
    (void)spawn_flags;
    return 0;
}

static int kovac_host_keep_open(posix_spawn_file_actions_t *actions, int fd) {
    // Even dup2(fd, fd) here clears FD_CLOEXEC (a POSIX spawn file action).
    return posix_spawn_file_actions_adddup2(actions, fd, fd);
}
