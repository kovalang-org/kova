// macOS's part of reading and writing what may wait (`os/posix/streams.h`).
//
// A pipe read with a stop waits for bytes through the stop, then reads; but readiness reserves
// no bytes, and another reader of the pipe can take them first. macOS has no read that never
// waits short of `O_NONBLOCK`, which is the open file's and so every sharer's (a child's blocking
// reads would fail with `EAGAIN`), nor a reader of its own (`/dev/fd/N` opens a duplicate of the
// same open file). So the `read` blocks, and a watcher thread, one for the process, started with
// the first such read, ends it at the stop: once the stop happens, by its time or a request, the
// watcher sends the reading thread SIGURG, whose handler does nothing and restarts no call, so
// the `read` fails with `EINTR` and the caller waits again through the stop, which gives its
// reason. A signal that arrives before the thread enters `read` is lost, so the watcher sends it
// again each millisecond until the read is over.
//
// SIGURG, as Go's runtime uses it: ignored by default, and sent by the system only for a socket's
// out-of-band data, to a process that asked for it. The runtime takes it only from its default
// or ignored; while a handler of anyone else's has it (a `std::Stop.on` that lists it, a C
// host's), nothing is sent and the read waits for bytes or the end, as a plain `read` does. So
// does a library's, which starts no thread of its own (`kova_service_start`).

// A pipe read under way: the thread reading and its stop, linked from `kova_pipe_reads.first`
// while the read may block. Its waiter's wakeup is the watcher's, so a request on the stop's
// chain wakes the watcher (`kova_wake`).
struct kova_pipe_read {
    pthread_t thread;
    const struct kova_stop *stop;
    struct kova_waiter waiter;
    struct kova_pipe_read *next, **link;
};

KOVA_STATE struct {
    pthread_mutex_t lock;
    struct kova_pipe_read *first;
    // The watcher's wakeup; none when there is no watcher. Each read's waiter has a copy, which
    // posts to the same one.
    struct kova_sys_wakeup wakeup;
    // When the watcher looks at the reads again by itself, on `kova_sys_monotonic`'s clock: a
    // read whose stop's time is earlier wakes it.
    uint64_t next;
} kova_pipe_reads = {.lock = PTHREAD_MUTEX_INITIALIZER, .next = UINT64_MAX};
KOVA_STATE pthread_once_t kova_pipe_reads_once = PTHREAD_ONCE_INIT;

static void kova_pipe_read_interrupt(int sig) {
    (void)sig;
}

// Whether SIGURG is still this runtime's handler.
static bool kova_pipe_read_signal_ours(void) {
    struct sigaction now;
    return sigaction(SIGURG, NULL, &now) == 0 && now.sa_handler == kova_pipe_read_interrupt;
}

static void *kova_pipe_read_watch(void *arg) {
    (void)arg;
    pthread_mutex_lock(&kova_pipe_reads.lock);
    for (;;) {
        uint64_t next = UINT64_MAX;
        bool ours = false, checked = false;
        for (struct kova_pipe_read *r = kova_pipe_reads.first; r != NULL; r = r->next) {
            const uint64_t until = kova_stop_until(r->stop);
            if (kova_stop_reason(r->stop) == 0) {
                if (until < next) next = until;
                continue;
            }
            if (!checked) {
                ours = kova_pipe_read_signal_ours();
                checked = true;
            }
            if (!ours) continue;
            (void)pthread_kill(r->thread, SIGURG);
            const uint64_t again = kova_sys_monotonic() + 1000000;
            if (again < next) next = again;
        }
        kova_pipe_reads.next = next;
        pthread_mutex_unlock(&kova_pipe_reads.lock);
        kova_sys_wait(&kova_pipe_reads.wakeup, NULL, 0, next);
        pthread_mutex_lock(&kova_pipe_reads.lock);
    }
    return NULL;
}

static void kova_pipe_read_start(void) {
    struct sigaction before;
    if (sigaction(SIGURG, NULL, &before) != 0) return;
    // The handler alone says: `sa_handler` and `sa_sigaction` share their storage, and a
    // default or ignored one can come with any flags. A parent's handler with `SA_SIGINFO`
    // leaves that flag behind on macOS when `exec` resets the handler to the default.
    if (before.sa_handler != SIG_DFL && before.sa_handler != SIG_IGN) return;
    if (kova_sys_wakeup_open(&kova_pipe_reads.wakeup) != 0) return;
    if (kova_service_start(kova_pipe_read_watch, NULL) != 0) {
        kova_sys_wakeup_close(&kova_pipe_reads.wakeup);
        return;
    }
    struct sigaction interrupt = {.sa_handler = kova_pipe_read_interrupt};
    sigemptyset(&interrupt.sa_mask);
    (void)sigaction(SIGURG, &interrupt, NULL);
}

// Any stop: the watcher ends a read at a request as at a time.
KOVA_SYS bool kova_sys_pipe_stoppable(const struct kova_stop *stop) {
    return stop != NULL;
}

// A `read` the watcher ends at the stop: -1 with `errno` `EINTR` then, and the caller waits again
// through the stop, which gives its reason. Without a watcher, a plain `read`.
static ssize_t kova_pipe_transfer(int fd, void *into, const uint8_t *out, size_t count, const struct kova_stop *stop, uint8_t *stopped) {
    pthread_once(&kova_pipe_reads_once, kova_pipe_read_start);
    sigset_t mask;
    if (kova_pipe_reads.wakeup.os[0] == 0 || (out != NULL &&
        (!kova_pipe_read_signal_ours() || pthread_sigmask(SIG_SETMASK, NULL, &mask) != 0 || sigismember(&mask, SIGURG)))) {
        if (out == NULL) return read(fd, into, count);
        // Without an interruptible write, use only a ready atomic piece.
        struct pollfd p = {fd, POLLOUT, 0};
        if (poll(&p, 1, 0) > 0) return write(fd, out, count > PIPE_BUF ? PIPE_BUF : count);
        errno = EAGAIN;
        return -1;
    }
    struct kova_pipe_read r = {.thread = pthread_self(), .stop = stop, .waiter = {.wakeup = kova_pipe_reads.wakeup}};
    // Linked before the stop's chain is, so a request that the check below misses finds the read
    // on the list once its wake reaches the watcher.
    pthread_mutex_lock(&kova_pipe_reads.lock);
    r.next = kova_pipe_reads.first;
    r.link = &kova_pipe_reads.first;
    if (r.next != NULL) r.next->link = &r.next;
    kova_pipe_reads.first = &r;
    const bool earlier = kova_stop_until(stop) < kova_pipe_reads.next;
    pthread_mutex_unlock(&kova_pipe_reads.lock);
    if (earlier) kova_sys_wakeup_post(&kova_pipe_reads.wakeup);
    *stopped = (uint8_t)kova_wait_begin(&r.waiter, stop);
    ssize_t n = -1;
    if (*stopped == 0) n = out == NULL ? read(fd, into, count) : write(fd, out, count);
    const int e = errno;
    pthread_mutex_lock(&kova_pipe_reads.lock);
    *r.link = r.next;
    if (r.next != NULL) r.next->link = r.link;
    pthread_mutex_unlock(&kova_pipe_reads.lock);
    kova_wait_end(&r.waiter);
    kova_posts_end(&r.waiter.wakeup);
    errno = e;
    return n;
}

KOVA_SYS ssize_t kova_sys_pipe_read(int fd, void *into, size_t count, const struct kova_stop *stop, uint8_t *stopped) {
    return kova_pipe_transfer(fd, into, NULL, count, stop, stopped);
}

// Use the same interruption as a pipe read, without changing flags shared with our parent.
KOVA_SYS int64_t kova_sys_log(const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    (void)at;
    const int fd = STDERR_FILENO;
    struct stat st;
    if (fstat(fd, &st) != 0) return -1;
    ssize_t n;
    if (S_ISSOCK(st.st_mode)) n = send(fd, items, count, MSG_DONTWAIT);
    else if (S_ISREG(st.st_mode)) n = write(fd, items, count);
    else {
        uint8_t stopped = 0;
        // Even after cancellation try ready bytes. Allow the watcher to interrupt a race
        // with another writer that took the space between poll and write.
        struct kova_stop probe = {.until = kova_sys_monotonic() + 1000000, .due = KOVA_TIMED_OUT};
        // A stop can take SIGURG away even during a write. Don't depend on
        // interruption for ordinary pipe backpressure. Keep the watcher for
        // a writer in another process racing the readiness check.
        if (S_ISFIFO(st.st_mode)) {
            struct pollfd p = {fd, POLLOUT, 0};
            if (poll(&p, 1, 0) <= 0) return 0;
            if (count > PIPE_BUF) count = PIPE_BUF;
        }
        if (kova_stop_reason(stop)) {
            struct pollfd p = {fd, POLLOUT, 0};
            if (poll(&p, 1, 0) <= 0) return -1;
            stop = &probe;
        }
        n = kova_pipe_transfer(fd, NULL, items, count, stop, &stopped);
        if (stopped) return -1;
    }
    return n < 0 && (errno == EAGAIN || errno == EINTR) ? 0 : n;
}
