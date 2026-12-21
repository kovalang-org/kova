#include <limits.h>

// Reading and writing what may wait: the bodies of `std::os`'s `read`, `read_all`, `file_write`
// and `sim_set_stdin`.

enum kova_stream_wait {
    KOVA_STREAM_DIRECT, KOVA_STREAM_POLL, KOVA_STREAM_EPOLL,
    KOVA_STREAM_HELPER, KOVA_STREAM_HELPER_FILE, KOVA_STREAM_READY_ONLY,
    KOVA_STREAM_TIMED_PIPE,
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
        const int r = kova_wait_fd(fd, events, stop, at);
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

// `os::read(world, stop, fd, regular, mut buf)`: the next bytes of the file, at most `count`,
// put at `items`, and how many, 0 at its end, or the failure, negative (`kova_os_failure`). On
// the real OS, for `NULL`, one `read`, retried when a signal interrupts it; through a capability
// with a stop, first a wait for the fd to have bytes, as standard input from a terminal or a
// pipe may not, beside the stop, which ends the wait with its reason, negative. A pipe read
// whose stop `kova_sys_pipe_stoppable` takes waits again if another reader takes the bytes
// (Linux: or fails if a nonblocking transfer isn't available). Disk files are always ready to
// read: one that `regular` says its open found (holding bytes) is read with no wait and no
// question about what it is. Else the simulated world's file `fd` of the process whose task runs, a pipe's waited
// for through the stop too, a switch point as every call through it (`kova_sim_desc_get`).
static int64_t kova_stream_read(void *world, void *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) {
    if (world == NULL) {
        enum kova_stream_wait mode = KOVA_STREAM_DIRECT;
        uint8_t stopped = stop == NULL || regular ? 0 : kova_stream_mode(fd, false, kova_sys_pipe_stoppable(stop), stop, &mode, at);
        if (stopped != 0) return -(int64_t)stopped;
        const ssize_t n = kova_real_read(fd, items, count, mode, true, stop, &stopped, at);
        if (stopped != 0) return -(int64_t)stopped;
        return n < 0 ? -(int64_t)kova_os_failure(errno) : (int64_t)n;
    }
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return -KOVA_CANCELLED;
    return kova_sim_desc_get(w, stop, kova_sim_desc(kova_sim_proc_now(w), fd), items, count, at);
}

KOVA_RT int64_t kova_native_os_read(void *world, void *stop, int32_t *file, bool regular, const struct kova_native_mut_bytes *bytes, const char *at) {
    return kova_stream_read(world, stop, *file, regular, bytes->items, bytes->count, at);
}

KOVA_RT int64_t kova_native_os_tty_read(void *world, void *stop, int32_t *file, const struct kova_native_mut_bytes *bytes, const char *at) {
    return kova_stream_read(world, stop, *file, false, bytes->items, bytes->count, at);
}

// Positional I/O never consumes or sets the descriptor's position. Nonempty reads of
// pipes and terminals fail at `pread` (`ESPIPE`), without waiting for bytes.
KOVA_RT uint8_t kova_native_os_read_exact_at(void *world, void *stop, int32_t fd, uint64_t offset, const struct kova_native_mut_bytes *bytes, const char *at) {
    uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    if (count == 0) return 0;
    if (offset > INT64_MAX) return 4;
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_read_exact_at(w, kova_sim_desc(kova_sim_proc_now(w), fd), offset, items, count);
    }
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

KOVA_RT uint8_t kova_native_os_write_at_ref(void *world, void *stop, int32_t *file, uint64_t offset, const struct kova_native_bytes *bytes, const char *at) {
    const int32_t fd = *file;
    const uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    if (count == 0) return 0;
    if (offset > INT64_MAX || count > INT64_MAX - offset) return kova_os_failure(EFBIG);
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_write_at(w, kova_sim_desc(kova_sim_proc_now(w), fd), offset, items, count);
    }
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

KOVA_RT uint8_t kova_os_set_size(void *world, void *stop, int32_t *file, uint64_t size, const char *at) {
    const int32_t fd = *file;
    if (size > INT64_MAX) return kova_os_failure(EFBIG);
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_set_size(w, kova_sim_desc(kova_sim_proc_now(w), fd), size);
    }
    for (;;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        if (kova_disk_ftruncate(fd, (off_t)size) == 0) return 0;
        if (errno != EINTR) return kova_os_failure(errno);
    }
}

KOVA_RT uint8_t kova_os_file_stat(void *world, void *stop, int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) {
    if (world == NULL) return kova_file_stat(fd, kind, size, mode, seconds, nanos);
    struct kova_world *w = kova_sim_here(world, at);
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    kova_sim_file_stat(w, kova_sim_desc(kova_sim_proc_now(w), fd), kind, size, mode, seconds, nanos);
    return 0;
}

// `os::sim_set_stdin(world, bytes)`: the world's standard input holds `bytes`, borrowed, in
// place of what it held unread.
KOVA_RT void kova_core_sim_set_stdin(void *world, const struct kova_native_bytes *bytes, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    w->in.f_count = 0;
    w->in_pos = 0;
    kova_put(&w->in, bytes->items, bytes->count);
}

// `os::is_tty(world, fd)`: whether the file descriptor is a terminal, `isatty`'s answer on
// the real OS, for `NULL`, false for one that is closed; in a simulated world, whether the
// process's file refers to its terminal (`testing::set_terminal`), a switch point as every
// call through it.
KOVA_RT bool kova_os_is_tty(void *world, int32_t fd, const char *at) {
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        return kova_sim_is_terminal(w, kova_sim_desc(kova_sim_proc_now(w), fd));
    }
    return kova_control_isatty(fd) == 1;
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
        const uint8_t stopped = kova_disk_job(kova_read_all_job, &r, stop, at);
        if (stopped != 0) return stopped;
        if (r.waits) kova_read_all_loop(&r, false);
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
#ifndef KOVA_LIBRARY
            // SIGPIPE is the host's in a library. In a program, only a broken stdout ends it.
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

KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) {
    return stderr_stream ? kova_stream_write(stop, STDERR_FILENO, items, count, KOVA_WRITE_STDERR, at)
                         : kova_stream_write(stop, STDOUT_FILENO, items, count, KOVA_WRITE_STDOUT, at);
}

// ptr::Mmap's private storage. Only the owner can supply the descriptor
// from which mapped_bytes writes the result slice.
struct kova_file_mapping {
    struct kova_native_bytes bytes;
    size_t *sim_refs;
};
_Static_assert(sizeof(struct kova_file_mapping) == 3 * sizeof(size_t), "Mmap storage");

KOVA_RT uint8_t kova_os_file_map(void *world, void *stop, int32_t fd, struct kova_file_mapping *out, const char *at) {
    struct kova_world *w = world ? kova_sim_here(world, at) : NULL;
    int stopped = kova_stop_reason(stop);
    if (stopped) return (uint8_t)stopped;
    struct kova_sim_file *sim = NULL;
    uint64_t size;
    if (w) {
        struct kova_sim_node *node = kova_sim_fd_node(w, kova_sim_desc(kova_sim_proc_now(w), fd));
        if (!node) return 4;
        sim = &node->file;
        size = sim->size;
    } else {
        struct stat st;
        while (kova_disk_fstat(fd, &st) < 0) {
            if (errno != EINTR) return kova_os_failure(errno);
            stopped = kova_stop_reason(stop);
            if (stopped) return (uint8_t)stopped;
        }
        if (!S_ISREG(st.st_mode)) return 4;
        if (st.st_size < 0) return KOVA_READ_TOO_LARGE;
        size = (uint64_t)st.st_size;
    }
    // Keep even the page-rounded range representable as a pointer difference.
    const long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) return 4;
    if (size > (size_t)PTRDIFF_MAX - (page - 1)) return KOVA_READ_TOO_LARGE;
    stopped = kova_stop_reason(stop);
    if (stopped) return (uint8_t)stopped;
    if (sim) {
        uint8_t *data = size ? malloc(size) : NULL;
        if (size && !data) return 4;
        if (!sim->mapping_refs) {
            sim->mapping_refs = malloc(sizeof(size_t));
            if (!sim->mapping_refs) {
                free(data);
                return 4;
            }
            *sim->mapping_refs = 1;
        }
        __atomic_fetch_add(sim->mapping_refs, 1, __ATOMIC_RELAXED);
        kova_sim_file_get(sim, 0, data, size);
        *out = (struct kova_file_mapping){{data, size}, sim->mapping_refs};
        return 0;
    }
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

KOVA_RT void kova_os_mapped_bytes(struct kova_native_bytes *out, const struct kova_file_mapping *m, const char *at) {
    (void)at;
    *out = m->bytes;
}

KOVA_RT void kova_os_file_unmap(struct kova_file_mapping *m, const char *at) {
    (void)at;
    if (m->sim_refs) {
        free((void *)m->bytes.items);
        kova_sim_mapping_drop(m->sim_refs);
    } else if (m->bytes.count) {
        (void)munmap((void *)m->bytes.items, m->bytes.count);
    }
}
