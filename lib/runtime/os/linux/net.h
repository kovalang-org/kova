// Linux's part of the network (`os/posix/net.h`).
#include <sys/epoll.h>

// One lazy, process-lifetime watcher for real HTTP handlers, independent of
// the task scheduler. A blocking poll only tells it the epoll fd is readable.
// Fetching the records, requesting their stops, and removing a registration
// all take the same lock: no event with a stale pointer can survive unwatch,
// even if the next exchange uses the same fd or reuses the stop's address.
KOVA_STATE struct kova_word_lock kova_net_watch_lock = KOVA_WORD_LOCK_INIT;
KOVA_STATE int kova_net_watch_epoll = -1;

static void *kova_net_watch_run(void *arg) {
    const int epoll = *(const int *)arg;
    const char *at = "HTTP disconnect watcher";
    for (;;) {
        struct pollfd p = {epoll, POLLIN, 0};
        const int ready = poll(&p, 1, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready != 1 || p.revents != POLLIN) kova_panic("could not wait on epoll", at);
        kova_word_lock_take(&kova_net_watch_lock);
        struct epoll_event events[32];
        const int n = epoll_wait(epoll, events, sizeof events / sizeof *events, 0);
        if (n < 0 && errno != EINTR) kova_panic("could not read epoll events", at);
        for (int i = 0; i < n; i++) kova_stop_cancel(events[i].data.ptr, KOVA_CANCELLED, NULL);
        kova_word_lock_drop(&kova_net_watch_lock);
    }
}

// Watch only end-of-stream or errors (EPOLLERR and EPOLLHUP are implicit),
// never readability. RDHUP sees FIN even behind unread bytes.
KOVA_SYS void kova_sys_hangup_watch(int fd, void *gone, const char *at) {
    kova_word_lock_take(&kova_net_watch_lock);
    const bool start = kova_net_watch_epoll < 0;
    if (start) {
        kova_net_watch_epoll = kova_fd_above_stdio(epoll_create1(EPOLL_CLOEXEC));
        if (kova_net_watch_epoll < 0)
            kova_panic("could not start the HTTP disconnect watcher", at);
    }
    struct epoll_event event = {.events = EPOLLRDHUP | EPOLLONESHOT, .data.ptr = gone};
    if (epoll_ctl(kova_net_watch_epoll, EPOLL_CTL_ADD, fd, &event) != 0)
        kova_panic("could not register a socket with the HTTP disconnect watcher", at);
    kova_word_lock_drop(&kova_net_watch_lock);
    if (start && kova_service_start(kova_net_watch_run, &kova_net_watch_epoll) != 0)
        kova_panic("could not start the HTTP disconnect watcher", at);
}

KOVA_SYS void kova_sys_hangup_unwatch(int fd, const char *at) {
    kova_word_lock_take(&kova_net_watch_lock);
    if (epoll_ctl(kova_net_watch_epoll, EPOLL_CTL_DEL, fd, NULL) != 0)
        kova_panic("could not unregister a socket from the HTTP disconnect watcher", at);
    kova_word_lock_drop(&kova_net_watch_lock);
}
