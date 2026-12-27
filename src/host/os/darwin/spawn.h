// What a child inherits. No tool runs under observation.

static int launch_stopped(struct launcher *l, int32_t *pid) {
    (void)l;
    (void)pid;
    return ENOSYS;
}

// macOS opens no pipe, socket or temporary file close-on-exec in one step, so a child another
// thread starts meanwhile would keep it: a test's reader would then wait for another test. A
// command that starts programs knows what each child gets instead, whatever the flags: the
// standard streams and the descriptors `kova` was started with, as far as they are open past
// exec now, and those the caller keeps.
static int kovac_host_inherit(posix_spawn_file_actions_t *actions, const int32_t *stdio, size_t stdio_len, short *spawn_flags) {
    // Build and check also launch tools concurrently. With no launch snapshot
    // only standard streams and explicitly kept descriptors are inherited.
    *spawn_flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
    int err = 0;
    for (int i = 0; i < 3 && err == 0; i++) {
        const int flags = fcntl(i, F_GETFD);
        if (((size_t)i >= stdio_len || stdio[i] == -1) && flags >= 0 && !(flags & FD_CLOEXEC))
            err = posix_spawn_file_actions_addinherit_np(actions, i);
    }
    for (size_t i = 0; i < kovac_host_launch.count && err == 0; i++) {
        const int flags = fcntl(kovac_host_launch.fds[i], F_GETFD);
        if (flags >= 0 && !(flags & FD_CLOEXEC)) err = posix_spawn_file_actions_addinherit_np(actions, kovac_host_launch.fds[i]);
    }
    return err;
}

static int kovac_host_keep_open(posix_spawn_file_actions_t *actions, int fd) {
    return posix_spawn_file_actions_addinherit_np(actions, fd);
}
