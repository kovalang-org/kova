// macOS's part of the network (`os/posix/net.h`).

// One lazy, process-lifetime watcher for real HTTP handlers, independent of the task
// scheduler, over a `kqueue`. A blocking poll only tells it the queue is readable. Fetching the
// events, requesting their stops, and removing a registration all take the same lock: no event
// with a stale pointer can survive unwatch (a removed registration takes its pending event with
// it), even if the next exchange uses the same fd or reuses the stop's address.
KOVA_STATE struct kova_word_lock kova_net_watch_lock = KOVA_WORD_LOCK_INIT;
KOVA_STATE int kova_net_watch_queue = -1;

// A socket's `EVFILT_READ` event, `EV_CLEAR`: reported once per change, bytes arriving or the
// peer's end (`EV_EOF`, which a failed connection sets too). Unread bytes alone cancel
// nothing; the event stays armed for the end behind them, and they don't report it again.
static void *kova_net_watch_run(void *arg) {
    const int queue = *(const int *)arg;
    const char *at = "HTTP disconnect watcher";
    const struct timespec none = {0, 0};
    for (;;) {
        struct pollfd p = {queue, POLLIN, 0};
        const int ready = poll(&p, 1, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready != 1 || p.revents != POLLIN) kova_panic("could not wait on kqueue", at);
        kova_word_lock_take(&kova_net_watch_lock);
        struct kevent events[32];
        const int n = kevent(queue, NULL, 0, events, sizeof events / sizeof *events, &none);
        if (n < 0 && errno != EINTR) kova_panic("could not read kqueue events", at);
        for (int i = 0; i < n; i++) {
            if ((events[i].flags & EV_EOF) == 0) continue;
            kova_stop_cancel(events[i].udata, KOVA_CANCELLED, NULL);
            // Once: the end is reported again on the next change.
            struct kevent off;
            EV_SET(&off, events[i].ident, EVFILT_READ, EV_DELETE, 0, 0, NULL);
            kevent(queue, &off, 1, NULL, 0, NULL);
        }
        kova_word_lock_drop(&kova_net_watch_lock);
    }
}

KOVA_SYS void kova_real_net_watch(struct kova_sock *s, void *gone, const char *at) {
    kova_word_lock_take(&kova_net_watch_lock);
    const bool start = kova_net_watch_queue < 0;
    if (start) {
        const int queue = kqueue();
        kova_net_watch_queue = queue < 0 || fcntl(queue, F_SETFD, FD_CLOEXEC) != 0 ? -1 : kova_fd_above_stdio(queue);
        if (kova_net_watch_queue < 0)
            kova_panic("could not start the HTTP disconnect watcher", at);
    }
    struct kevent event;
    EV_SET(&event, (uintptr_t)s->fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, gone);
    if (kevent(kova_net_watch_queue, &event, 1, NULL, 0, NULL) != 0)
        kova_panic("could not register a socket with the HTTP disconnect watcher", at);
    kova_word_lock_drop(&kova_net_watch_lock);
    if (start && kova_service_start(kova_net_watch_run, &kova_net_watch_queue) != 0)
        kova_panic("could not start the HTTP disconnect watcher", at);
}

// A registration the watcher removed as it reported the end is gone already (`ENOENT`).
KOVA_SYS void kova_real_net_unwatch(struct kova_sock *s, const char *at) {
    kova_word_lock_take(&kova_net_watch_lock);
    struct kevent event;
    EV_SET(&event, (uintptr_t)s->fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    if (kevent(kova_net_watch_queue, &event, 1, NULL, 0, NULL) != 0 && errno != ENOENT)
        kova_panic("could not unregister a socket from the HTTP disconnect watcher", at);
    kova_word_lock_drop(&kova_net_watch_lock);
}

// Each unwatch already removes its registration.
KOVA_SYS void kova_sys_hangup_close(struct kova_sock *s, const char *at) {
    (void)s;
    (void)at;
}
