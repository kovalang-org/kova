// Children awaited, asked and ended, and the pipes and descriptors they are heard through.

void kovac_host_stop_guard(int32_t fd) {
    while (write(fd, "x", 1) < 0 && errno == EINTR) {}
}

int32_t kovac_host_wait(int32_t pid, int32_t *status) {
    int s;
    for (;;) {
        if (waitpid(pid, &s, 0) > 0) {
            *status = s;
            return 0;
        }
        if (errno != EINTR) return errno;
    }
}

bool kovac_host_exited(int32_t pid) {
    siginfo_t info = {0};
    return waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid != 0;
}

bool kovac_host_killed(int32_t pid) {
    siginfo_t info = {0};
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0) {
        if (errno != EINTR) return false;
    }
    return info.si_code == CLD_KILLED || info.si_code == CLD_DUMPED;
}

int32_t kovac_host_wait_exited(int32_t pid) {
    siginfo_t info;
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0) {
        if (errno != EINTR) return errno;
    }
    return 0;
}

int32_t kovac_host_fork(void) {
    kovac_host_set_launch_signal(2, false);
    errno = 0;
    return fork();
}

int32_t kovac_host_status_kind(int32_t status, int32_t *value) {
    if (WIFEXITED(status)) {
        *value = WEXITSTATUS(status);
        return 0;
    }
    if (WIFSIGNALED(status)) {
        *value = WTERMSIG(status);
        return 1;
    }
    *value = 0;
    return 2;
}

void kovac_host_kill(int32_t pid) {
    kill(pid, SIGKILL);
}

void kovac_host_ask_to_end(int32_t pid) {
    kill(pid, SIGTERM);
}

int64_t kovac_host_read(int32_t fd, uint8_t *out, size_t out_len) {
    for (;;) {
        const ssize_t n = read(fd, out, out_len);
        if (n >= 0) return n;
        if (errno != EINTR) return -errno;
    }
}

int64_t kovac_host_ready(const int32_t *fds, size_t fds_len, int32_t exit_watch, int32_t timeout_ms) {
    if (fds_len > 30) return -EINVAL;
    struct pollfd p[32];
    size_t n = 0;
    for (size_t i = 0; i < fds_len; i++) p[n++] = (struct pollfd){fds[i], POLLIN, 0};
    if (exit_watch >= 0) p[n++] = (struct pollfd){exit_watch, POLLIN, 0};
    for (;;) {
        const int r = poll(p, (nfds_t)n, timeout_ms);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        int64_t ready = 0;
        for (size_t i = 0; i < fds_len; i++)
            if (p[i].revents != 0) ready |= (int64_t)1 << i;
        if (exit_watch >= 0 && p[fds_len].revents != 0) ready |= (int64_t)1 << 31;
        return ready;
    }
}
