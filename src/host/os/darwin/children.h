// A pipe, and a child's exit as a descriptor.

int32_t kovac_host_pipe(int32_t *fds, size_t fds_len) {
    if (fds_len < 2) return EINVAL;
    int p[2];
    if (pipe(p) != 0) return errno;
    fcntl(p[0], F_SETFD, FD_CLOEXEC);
    fcntl(p[1], F_SETFD, FD_CLOEXEC);
    fds[0] = p[0];
    fds[1] = p[1];
    return 0;
}

int32_t kovac_host_exit_watch(int32_t pid) {
    const int kq = kqueue();
    if (kq < 0) return -2;
    fcntl(kq, F_SETFD, FD_CLOEXEC);
    struct kevent change;
    EV_SET(&change, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    if (kevent(kq, &change, 1, NULL, 0, NULL) != 0) {
        const int err = errno;
        close(kq);
        return err == ESRCH ? -1 : -2;
    }
    return kq;
}
