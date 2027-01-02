#include <limits.h>

// Reading and writing what may wait, on the real OS: the bodies of `std::os`'s `read_all` and
// `file_write`, and what `core/streams.h` asks of the system.

enum kova_stream_wait {
    KOVA_STREAM_DIRECT, KOVA_STREAM_POLL, KOVA_STREAM_EPOLL,
    KOVA_STREAM_HELPER, KOVA_STREAM_HELPER_FILE, KOVA_STREAM_READY_ONLY,
    KOVA_STREAM_TIMED_PIPE, KOVA_STREAM_BULK_WRITE,
};

#ifdef KOVA_INTERNAL_IO_EPOLL
struct kova_stream_probe {
    int fd;
    enum kova_stream_wait mode;
    bool timed_read;
};

static void kova_stream_probe_job(void *data) {
    struct kova_stream_probe *p = data;
    struct stat st;
    int r;
    do r = fstat(p->fd, &st); while (r < 0 && errno == EINTR);
    p->mode = KOVA_STREAM_HELPER;
    if (r < 0) return;
    if (p->timed_read && S_ISFIFO(st.st_mode)) p->mode = KOVA_STREAM_TIMED_PIPE;
    else if (S_ISFIFO(st.st_mode) || S_ISSOCK(st.st_mode) ||
             (S_ISCHR(st.st_mode) && kova_sys_kernel_tty(p->fd, st.st_rdev)))
        p->mode = KOVA_STREAM_EPOLL;
    else if (S_ISREG(st.st_mode)) p->mode = KOVA_STREAM_HELPER_FILE;
}
#endif

static uint8_t kova_stream_mode(int fd, bool stat_threaded, bool timed_read, const struct kova_stop *stop,
                                enum kova_stream_wait *mode, const char *at) {
    *mode = KOVA_STREAM_DIRECT;

#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_native_active()) {
        // Classification is valid for this borrow, never for the numeric fd
        // across operations. Even inherited stdio can be rebound between calls.
        struct kova_stream_probe p = {.fd = fd, .timed_read = timed_read};
        const uint8_t stopped = kova_io_borrow_until(kova_stream_probe_job, &p, stop, at);
        *mode = p.mode;
        return stopped;
    }
#else
    (void)stop;
    (void)at;
#endif
    // Keep the threaded path: read-all and write do not wait on normal files.
    if (!stat_threaded) *mode = KOVA_STREAM_POLL;
    struct stat st;
    if ((stat_threaded || timed_read) && fstat(fd, &st) == 0 && !S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode))
        *mode = timed_read && S_ISFIFO(st.st_mode) ? KOVA_STREAM_TIMED_PIPE : KOVA_STREAM_POLL;
    return 0;
}

static int kova_stream_poll(int fd, short events, const struct kova_stop *stop, const char *at) {
    for (;;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return stopped;
        struct pollfd p = {fd, events, 0};
        if (poll(&p, 1, 0) > 0) return kova_stop_reason(stop);
        const int r = kova_wait_on(&(struct kova_sys_ready){fd, events}, 1, stop, at);
        if (r != 0) return r;
    }
}

struct kova_stream_transfer {
    int fd;
    short events;
    union { uint8_t *in; const uint8_t *out; } buf;
    size_t count;
    bool retry_intr;
    bool timed_pipe;
    enum kova_stream_wait mode;
    const struct kova_stop *poll_stop;
    const char *at;
    uint8_t stopped;
    ssize_t n;
};

static void kova_stream_run(void *data) {
    struct kova_stream_transfer *p = data;
    if (p->fd >= 0) switch (p->mode) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    case KOVA_STREAM_BULK_WRITE:
        // Too much to copy on the worker. Still try the whole print without waiting: the
        // caller must be able to park beside its stop if the pipe fills partway through.
        if (kova_now_write(p->fd, p->buf.out, p->count, &p->n)) return;
        break;
#endif
    case KOVA_STREAM_READY_ONLY: {
        struct pollfd poll_fd = {p->fd, p->events, 0};
        int ready;
        do ready = poll(&poll_fd, 1, 0); while (ready < 0 && errno == EINTR);
        if (ready <= 0) {
            p->stopped = (uint8_t)kova_stop_reason(p->poll_stop);
            return;
        }
        break;
    }
    case KOVA_STREAM_POLL:
    case KOVA_STREAM_HELPER:
    case KOVA_STREAM_HELPER_FILE:
        p->stopped = kova_stream_poll(p->fd, p->events, p->poll_stop, p->at);
        if (p->stopped != 0) return;
        break;
    default:
        break;
    }
    if (p->timed_pipe) {
        p->n = kova_sys_pipe_read(p->fd, p->buf.in, p->count, p->poll_stop, &p->stopped);
        return;
    }
    do p->n = p->events == POLLIN ? read(p->fd, p->buf.in, p->count) : write(p->fd, p->buf.out, p->count);
    while (p->retry_intr && p->n < 0 && errno == EINTR);
}

#ifdef KOVA_INTERNAL_IO_EPOLL
#ifdef KOVA_CPU_FIBERS
static bool kova_stream_direct(void (*run)(void *), void *data) {
    return run == kova_stream_run && ((struct kova_stream_transfer *)data)->mode == KOVA_STREAM_DIRECT;
}
#endif

// Borrowed calls that can finish on the worker. Even a read-only close goes to a helper:
// it can drop the last reference to an unlinked file and free its blocks.
static bool kova_disk_now(void (*run)(void *), void *data) {
    if (run == kova_stream_run) {
        struct kova_stream_transfer *p = data;
        if (p->mode != KOVA_STREAM_DIRECT && p->mode != KOVA_STREAM_HELPER_FILE &&
            !(p->mode == KOVA_STREAM_EPOLL && p->events == POLLOUT)) return false;
        if (p->events == POLLIN) return kova_now_read(p->fd, p->buf.in, p->count, -1, &p->n);
        if (p->mode == KOVA_STREAM_HELPER_FILE) return false;
        if (p->count <= KOVA_NOW_BYTES) return kova_now_write(p->fd, p->buf.out, p->count, &p->n);
        p->mode = KOVA_STREAM_BULK_WRITE;
        return false;
    }
    if (run == kova_disk_run_pread) {
        struct kova_disk_args_pread *p = data;
        return p->d >= 0 && kova_now_read(p->a, p->b, p->c, p->d, &p->result);
    }
    if (run == kova_disk_run_fstat) {
        struct kova_disk_args_fstat *p = data;
        if (!kova_now_holds(p->a)) return false;
        run(data);
        return true;
    }
    if (run == kova_stream_probe_job) {
        if (!kova_now_holds(((struct kova_stream_probe *)data)->fd)) return false;
        run(data);
        return true;
    }
    if (run == kova_disk_run_stat) {
        struct kova_disk_args_stat *p = data;
        return kova_now_stat(p->a, p->b, &p->result);
    }
    return false;
}
#endif

// Readiness doesn't commit a transfer: another user can win the bytes or
// space. Never change inherited flags. A claimed transfer keeps its borrow
// until it returns and reports its result even if a stop arrives meanwhile.
static uint8_t kova_stream_xfer(struct kova_stream_transfer *p, enum kova_stream_wait mode,
                                const struct kova_stop *stop, const char *at) {
    p->mode = mode;
    p->poll_stop = stop;
    p->at = at;
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_native_active()) {
        if (mode == KOVA_STREAM_EPOLL) {
            kova_io_park_fds(&p->fd, 1, p->events == POLLIN ? EPOLLIN : EPOLLOUT, NULL, stop, UINT64_MAX, true, at);
        }
        // Even poll(0) can call into a filesystem/device daemon. A ready-only
        // diagnostic can still be dispatched after stop, but never waits for room.
        const uint8_t stopped = kova_io_borrow_until(kova_stream_run, p, mode == KOVA_STREAM_READY_ONLY ? NULL : stop, at);
        return stopped != 0 ? stopped : p->stopped;
    }
#endif
    kova_stream_run(p);
    return p->stopped;
}

static ssize_t kova_real_read(int fd, uint8_t *items, size_t count, enum kova_stream_wait mode,
                              bool retry_intr, const struct kova_stop *stop, uint8_t *stopped, const char *at) {
    const bool timed_pipe = mode == KOVA_STREAM_TIMED_PIPE;
    // Watch the original fd, which has the FIFO's writer history for HUP.
    if (timed_pipe) mode = kova_io_native_active() ? KOVA_STREAM_EPOLL : KOVA_STREAM_POLL;
    struct kova_stream_transfer p = {.fd = fd, .events = POLLIN, .buf.in = items,
        .count = count, .retry_intr = retry_intr, .timed_pipe = timed_pipe};
    for (;;) {
        *stopped = kova_stream_xfer(&p, mode, stop, at);
        if (*stopped != 0 || p.n >= 0 || !timed_pipe ||
            (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) return p.n;
        // Readiness was only a hint. Re-wait through the original stop,
        // which computes the remaining time from its absolute deadline.
    }
}

// One `read`, retried when a signal interrupts it; through a capability
// with a stop, first a wait for the fd to have bytes, as standard input from a terminal or a
// pipe may not, beside the stop, which ends the wait with its reason, negative. A pipe read
// whose stop `kova_sys_pipe_stoppable` takes waits again if another reader takes the bytes
// (Linux: or fails if a nonblocking transfer isn't available). Disk files are always ready to
// read: one that `regular` says its open found (holding bytes) is read with no wait and no
// question about what it is.
KOVA_SYS int64_t kova_real_file_read(const struct kova_stop *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) {
    enum kova_stream_wait mode = KOVA_STREAM_DIRECT;
    uint8_t stopped = stop == NULL || regular ? 0 : kova_stream_mode(fd, false, kova_sys_pipe_stoppable(stop), stop, &mode, at);
    if (stopped != 0) return -(int64_t)stopped;
    const ssize_t n = kova_real_read(fd, items, count, mode, true, stop, &stopped, at);
    if (stopped != 0) return -(int64_t)stopped;
    return n < 0 ? -(int64_t)kova_os_failure(errno) : (int64_t)n;
}

// Of a pipe or a terminal it fails at `pread` (`ESPIPE`).
KOVA_SYS uint8_t kova_real_read_exact_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, uint8_t *items, size_t count, const char *at) {
    (void)at;
    for (size_t done = 0; done < count;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        if (done > INT64_MAX - offset) return 4;
        const size_t left = count - done;
        const size_t piece = left > SSIZE_MAX ? SSIZE_MAX : left;
        const off_t pos = (off_t)(offset + done);
        ssize_t n;
#ifdef KOVA_INTERNAL_IO_EPOLL
        // Redirected stdin can be a device or a regular file. Keep its
        // potentially blocking read off the worker.
        if (fd < 3 && kova_io_native_active()) {
            struct kova_disk_args_pread p = {.a = fd, .b = items + done, .c = piece, .d = pos};
            const uint8_t undispatched = kova_io_borrow_until(kova_disk_run_pread, &p, stop, at);
            if (undispatched != 0) return undispatched;
            n = p.result;
        } else
#endif
        n = kova_disk_pread(fd, items + done, piece, pos);
        if (n == 0) return KOVA_UNEXPECTED_EOF;
        if (n < 0) {
            if (errno == EINTR) continue;
            return kova_os_failure(errno);
        }
        done += (size_t)n;
    }
    return 0;
}

KOVA_SYS uint8_t kova_real_write_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, const uint8_t *items, size_t count) {
    for (size_t done = 0; done < count;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        const size_t left = count - done;
        const ssize_t n = kova_disk_pwrite(fd, items + done, left > SSIZE_MAX ? SSIZE_MAX : left, (off_t)(offset + done));
        if (n == 0) return 4;
        if (n < 0) {
            if (errno == EINTR) continue;
            return kova_os_failure(errno);
        }
        done += (size_t)n;
    }
    return 0;
}

KOVA_SYS uint8_t kova_real_set_size(const struct kova_stop *stop, int32_t fd, uint64_t size) {
    for (;;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        if (kova_disk_ftruncate(fd, (off_t)size) == 0) return 0;
        if (errno != EINTR) return kova_os_failure(errno);
    }
}

// A descriptor's own inode, even after its name is removed or replaced.
KOVA_SYS uint8_t kova_real_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    struct stat st;
    int r;
    do r = kova_disk_fstat(fd, &st);
    while (r < 0 && errno == EINTR);
    if (r < 0) return kova_os_failure(errno);
    kova_stat_fields(&st, kind, size, mode, seconds, nanos);
    return 0;
}

KOVA_SYS bool kova_real_is_tty(int32_t fd) {
    return kova_control_isatty(fd) == 1;
}

KOVA_SYS uint8_t kova_real_file_map(const struct kova_stop *stop, int32_t fd, struct kova_file_mapping *out) {
    int stopped = kova_stop_reason(stop);
    if (stopped) return (uint8_t)stopped;
    struct stat st;
    while (kova_disk_fstat(fd, &st) < 0) {
        if (errno != EINTR) return kova_os_failure(errno);
        stopped = kova_stop_reason(stop);
        if (stopped) return (uint8_t)stopped;
    }
    if (!S_ISREG(st.st_mode)) return 4;
    if (st.st_size < 0) return KOVA_READ_TOO_LARGE;
    const uint64_t size = (uint64_t)st.st_size;
    // Keep even the page-rounded range representable as a pointer difference.
    const long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) return 4;
    if (size > (size_t)PTRDIFF_MAX - (page - 1)) return KOVA_READ_TOO_LARGE;
    stopped = kova_stop_reason(stop);
    if (stopped) return (uint8_t)stopped;
    if (!size) return 0;
    void *data = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (data == MAP_FAILED) return kova_os_failure(errno);
    if (!data) {
        (void)munmap(data, size);
        return 4;
    }
    *out = (struct kova_file_mapping){{data, size}, NULL};
    return 0;
}

KOVA_SYS void kova_real_file_unmap(const struct kova_native_bytes *bytes) {
    (void)munmap((void *)bytes->items, bytes->count);
}

// `close` isn't retried on `EINTR`: on Linux the descriptor is closed already.
KOVA_SYS void kova_real_close(int32_t file) {
    kova_disk_close(file);
}

struct kova_read_all {
    const struct kova_stop *stop;
    int fd;
    size_t limit;
    enum kova_stream_wait mode;
    bool waits; // Epoll: the fd may wait, so the caller reads it through its stop.
    bool small_regular; // Its own open classified it and the initial buffer fit at that point.
    const char *at;
    uint8_t result;
    kova_string text;
};

static void kova_read_all_loop(struct kova_read_all *r, bool classify_threaded) {
    const int fd = r->fd;
    const size_t limit = r->limit;
    enum kova_stream_wait mode = r->mode;
    const char *at = r->at;
    uint8_t stopped = 0;
    size_t len = 0;
    size_t cap = KOVA_READ_ALL_INITIAL_CAP;
    // A file's size is only a hint: it may change while it's read. Start at the room the
    // doubling below would end with for all of it, the NUL and the read that finds the end, so
    // a file that holds still never grows the buffer, and blocks keep the doubling's sizes. A
    // size no doubling reaches (a sparse 2^63 - 1) stops at 2^63, which the heap refuses.
    struct stat st;
    if (!r->small_regular && fstat(fd, &st) == 0) {
        if (S_ISREG(st.st_mode)) {
            if ((uint64_t)st.st_size < limit)
                while (cap - 2 < (uint64_t)st.st_size && cap <= SIZE_MAX / 2) cap *= 2;
        } else if (classify_threaded && !S_ISDIR(st.st_mode)) {
            // A stoppable native read uses the same metadata to decide how to wait.
            mode = S_ISFIFO(st.st_mode) && kova_sys_pipe_stoppable(r->stop)
                ? KOVA_STREAM_TIMED_PIPE : KOVA_STREAM_POLL;
        }
    }
    uint8_t *buf = kova_alloc(cap, at);
    for (;;) {
        // Room for the NUL after the bytes.
        if (cap - len < 2) {
            buf = kova_resize(buf, cap * 2, 1, at);
            cap *= 2;
        }
        const size_t room = cap - len - 1;
        const size_t left = limit - len;
        const size_t piece = room <= left ? room : left + 1;
        const ssize_t n = kova_real_read(fd, buf + len, piece, mode, false, mode == KOVA_STREAM_DIRECT ? NULL : r->stop, &stopped, at);
        if (stopped != 0) {
            free(buf);
            r->result = stopped;
            return;
        }
        if (n > 0) {
            if ((size_t)n > left) {
                free(buf);
                r->result = KOVA_READ_TOO_LARGE;
                return;
            }
            len += (size_t)n;
            continue;
        }
        if (n == 0) break;
        // `EAGAIN`: a descriptor another program made non-blocking, waited for again.
        if (errno == EINTR || (mode != KOVA_STREAM_DIRECT && (errno == EAGAIN || errno == EWOULDBLOCK))) continue;
        free(buf);
        r->result = kova_os_failure(errno);
        return;
    }
    buf[len] = 0;
    r->text = (kova_string){buf, len, cap};
}

#ifdef KOVA_INTERNAL_IO_EPOLL
// One borrow for a file on a disk: classify it, then read it whole on the
// helper, as the threaded backend reads one. Anything else may wait, so it
// returns to the caller, which reads it through its stop.
static void kova_read_all_job(void *data) {
    struct kova_read_all *r = data;
    if (r->stop != NULL && !r->small_regular) {
        struct kova_stream_probe p = {.fd = r->fd, .timed_read = kova_sys_pipe_stoppable(r->stop)};
        kova_stream_probe_job(&p);
        if (p.mode != KOVA_STREAM_HELPER_FILE) {
            r->mode = p.mode;
            r->waits = true;
            return;
        }
    }
    kova_read_all_loop(r, false);
}
#endif

// `os::read_all(stop, mut fd, read_kind, limit, mut text)`: snapshot the descriptor before handing work
// to the backend. Read it to its end into `*out`, an owned string, and give
// 0, or the failure, with `*out` left as it was. It reads until a read gives nothing, and
// trusts no size the OS reports. A pipe, a socket or a terminal is waited for through
// `stop` (NULL for none), which ends the read with its reason, what was read dropped.
// A pipe whose stop `kova_sys_pipe_stoppable` takes is read as `os::read` reads it.
KOVA_RT uint8_t kova_os_read_all(void *stop, int32_t *fd, uint8_t read_kind, size_t limit, kova_string *out, const char *at) {
    struct kova_read_all r = {.stop = stop, .fd = *fd, .limit = limit, .mode = KOVA_STREAM_DIRECT,
        .small_regular = read_kind == KOVA_READ_SMALL_REGULAR, .at = at};
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_native_active()) {
        // A small file's reads each try without a helper. A larger one keeps one helper for the
        // whole operation: copying it would keep the worker's other tasks.
        struct stat st;
        if (r.fd >= 3 && kova_now_holds(r.fd) && fstat(r.fd, &st) == 0 && S_ISREG(st.st_mode) && (uint64_t)st.st_size < KOVA_NOW_BYTES / 2) {
            r.mode = KOVA_STREAM_HELPER_FILE;
            kova_read_all_loop(&r, false);
        } else {
            const uint8_t stopped = kova_disk_job(kova_read_all_job, &r, stop, at);
            if (stopped != 0) return stopped;
            if (r.waits) kova_read_all_loop(&r, false);
        }
    } else
#endif
    kova_read_all_loop(&r, stop != NULL);
    if (r.result != 0) return r.result;
    kova_drop_string(out);
    *out = r.text;
    return 0;
}

enum kova_write_kind { KOVA_WRITE_FILE, KOVA_WRITE_STDOUT, KOVA_WRITE_STDERR };

// One write loop for print, file and terminal writes. Stdout and stderr print
// try the original bulk write first, even with a stop: don't add a readiness syscall
// or split a write that the kernel could accept whole. EAGAIN then lets us wait with
// the same stop as for an opened file, without changing the inherited flags.
static uint8_t kova_stream_write(void *stop, int32_t fd, const uint8_t *items, size_t count,
                                 enum kova_write_kind kind, const char *at) {
    if (count == 0) return 0;
    const bool print = kind != KOVA_WRITE_FILE;
    enum kova_stream_wait mode = KOVA_STREAM_DIRECT;
    uint8_t stopped = (uint8_t)kova_stop_reason(stop);
    if (stopped != 0) {
        if (kind != KOVA_WRITE_STDERR) return stopped;
        mode = KOVA_STREAM_READY_ONLY;
    } else if (!print && stop != NULL) {
        stopped = kova_stream_mode(fd, true, false, stop, &mode, at);
        if (stopped != 0) return stopped;
    }
    size_t done = 0;
    for (;;) {
        // Keep print's bulk attempts after EAGAIN too. Limit other stream
        // writes and ready-only diagnostics after a readiness hint.
        const size_t left = count - done;
        const bool bulk = mode == KOVA_STREAM_DIRECT || mode == KOVA_STREAM_HELPER_FILE ||
                          (print && mode != KOVA_STREAM_READY_ONLY);
        const size_t piece = bulk || left <= PIPE_BUF ? left : PIPE_BUF;
        struct kova_stream_transfer p = {.fd = fd, .events = POLLOUT, .buf.out = items + done, .count = piece};
        stopped = kova_stream_xfer(&p, mode, stop, at);
        if (stopped != 0) return stopped;
        if (p.n > 0) {
            done += (size_t)p.n;
            if (done == count) return 0;
        } else if (p.n == 0) {
            return kova_os_failure(EIO);
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (mode == KOVA_STREAM_READY_ONLY) return (uint8_t)kova_stop_reason(stop);
            if (mode == KOVA_STREAM_DIRECT) {
                stopped = kova_stream_mode(fd, false, false, stop, &mode, at);
                if (stopped != 0) return stopped;
            }
        } else if (errno != EINTR) {
#if !defined(KOVA_LIBRARY) && !defined(KOVA_ABSENT_SIGNAL)
            // SIGPIPE is the host's in a library and on iOS. In a program, only a broken stdout ends it.
            if (errno == EPIPE && fd == STDOUT_FILENO) kova_exit_by_signal(SIGPIPE);
#endif
            return kova_os_failure(errno);
        }
        if (mode != KOVA_STREAM_READY_ONLY && stop != NULL) {
            stopped = (uint8_t)kova_stop_reason(stop);
            if (stopped != 0) return stopped;
        }
    }
}

KOVA_RT uint8_t kova_native_os_file_write_ref(void *stop, int32_t *fd, const struct kova_native_bytes *bytes, const char *at) {
    return kova_stream_write(stop, *fd, bytes->items, bytes->count, KOVA_WRITE_FILE, at);
}

KOVA_RT uint8_t kova_native_os_tty_write_ref(void *stop, int32_t fd, const struct kova_native_bytes *bytes, const char *at) {
    return kova_stream_write(stop, fd, bytes->items, bytes->count, KOVA_WRITE_FILE, at);
}
