// The waits, clocks and unmapping of `os/sys.h` as the POSIX systems share them: what a wait
// waits for is a descriptor, and one `poll` waits for several.

// `poll`'s own record under the interface's names, and its bits, so a wait translates nothing.
#define KOVA_SYS_READ POLLIN
struct kova_sys_ready {
    int fd;
    short events, ready;
};
_Static_assert(sizeof(struct kova_sys_ready) == sizeof(struct pollfd) &&
    offsetof(struct kova_sys_ready, fd) == offsetof(struct pollfd, fd) &&
    offsetof(struct kova_sys_ready, events) == offsetof(struct pollfd, events) &&
    offsetof(struct kova_sys_ready, ready) == offsetof(struct pollfd, revents), "a wait's record is poll's");

KOVA_SYS void kova_sys_wait(struct kova_sys_ready *on, size_t n, int ms) {
    poll((struct pollfd *)on, (nfds_t)n, ms);
}

KOVA_SYS void kova_sys_wakeup_close(int fd) {
    close(fd);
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

KOVA_SYS void kova_sys_sleep(uint64_t ns) {
    struct timespec left = {(time_t)(ns / 1000000000u), (long)(ns % 1000000000u)};
    while (nanosleep(&left, &left) != 0 && errno == EINTR) {
    }
}

KOVA_SYS void kova_sys_yield(void) {
    sched_yield();
}

KOVA_SYS void kova_sys_unmap(void *p, size_t n) {
    (void)munmap(p, n);
}
