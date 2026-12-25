// The waits, clocks and unmapping of `os/sys.h` as the POSIX systems share them: a wakeup and what
// a wait waits for are descriptors, and one `poll` waits for several.

// Ready once `poll` finds one of `events` (`POLLIN`, `POLLOUT`) on `fd`, or an error or its end.
struct kova_sys_ready {
    int fd;
    short events;
};

// The milliseconds `poll` and `epoll_wait` take to wait until the monotonic clock reads `until`:
// rounded up, so the wait never ends before it, and -1 for no time.
KOVA_SYS int kova_poll_ms(uint64_t until) {
    if (until == UINT64_MAX) return -1;
    const uint64_t now = kova_sys_monotonic();
    const uint64_t ns = until > now ? until - now : 0;
    const uint64_t ms = ns / 1000000 + (ns % 1000000 != 0);
    return ms > INT32_MAX ? INT32_MAX : (int)ms;
}

KOVA_SYS void kova_sys_wait(const struct kova_sys_wakeup *w, const struct kova_sys_ready *on, size_t n, uint64_t until) {
    const int saved = errno;
    if (w == NULL) {
        // No descriptor, so a program that has run out of them still sleeps. Nobody wakes the
        // word but by a wake meant for one that was at its address before.
        uint32_t word = 0;
        kova_sys_address_wait_until(&word, 0, until);
    } else {
        struct pollfd p[KOVA_SYS_READY_MAX + 1];
        p[0] = (struct pollfd){w->os[0], POLLIN, 0};
        for (size_t i = 0; i < n; i++) p[i + 1] = (struct pollfd){on[i].fd, on[i].events, 0};
        // A post that comes once `poll` has looked is the next wait's.
        if (poll(p, (nfds_t)n + 1, kova_poll_ms(until)) > 0 && p[0].revents != 0) kova_sys_wakeup_take(w);
    }
    errno = saved;
}

KOVA_SYS kova_sys_error kova_sys_wakeup_open(struct kova_sys_wakeup *w) {
    if (w->os[0] != 0) return 0;
    const int saved = errno;
    const int fd = kova_fd_above_stdio(kova_sys_wakeup_new());
    const kova_sys_error e = fd < 0 ? errno : 0;
    if (fd >= 0) w->os[0] = fd;
    errno = saved;
    return e;
}

KOVA_SYS void kova_sys_wakeup_close(struct kova_sys_wakeup *w) {
    if (w->os[0] == 0) return;
    const int saved = errno;
    close(w->os[0]);
    errno = saved;
    *w = (struct kova_sys_wakeup){0};
}

KOVA_SYS uint64_t kova_sys_monotonic(void) {
    struct timespec now;
    clock_gettime(KOVA_SYS_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
}

KOVA_SYS uint32_t kova_sys_wall(int64_t *seconds) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    *seconds = (int64_t)now.tv_sec;
    return (uint32_t)now.tv_nsec;
}

KOVA_SYS void kova_sys_yield(void) {
    sched_yield();
}

KOVA_SYS void kova_sys_unmap(void *p, size_t n) {
    (void)munmap(p, n);
}
