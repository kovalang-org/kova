// `std::tty` operations: the bodies of `std::os`'s
// `tty_*`. The controlling terminal, `/dev/tty`, on the real OS; a simulated world's, under
// `testing::set_terminal`, is `sim_process.h`'s, with no modes but a count of `tty::Raw`. A
// mode is changed only as long as a call or `tty::Raw` needs it. Independently opened
// descriptors still address the same controlling terminal. The newest live request sets
// its mode; ending an older request splices it out without undoing the newer one.
struct kova_tty_change {
    struct kova_tty_change *older, *newer;
    struct termios before;
    int fd; // -1 when no change needed tracking.
};

KOVA_STATE struct {
    struct kova_tty_change *top; // Under kova_signals.lock and the signal transition.
    // Odd while a baseline is published. Atomic bytes and generation let a synchronous
    // panic read a coherent snapshot without waiting on the interrupted thread.
    unsigned long epoch;
    unsigned char first[sizeof(struct termios)];
} kova_tty;
_Static_assert(__atomic_always_lock_free(sizeof(unsigned long), 0) &&
               __atomic_always_lock_free(sizeof(unsigned char), 0), "tty snapshot must be lock-free");

#ifndef KOVA_LIBRARY
static bool kova_tty_active(void) { return kova_tty.top != NULL; }
#endif

static int kova_tty_apply(int fd, const struct termios *want) {
    int result;
    do result = tcsetattr(fd, TCSANOW, want);
    while (result != 0 && errno == EINTR);
    return result == 0 ? 0 : errno;
}

// One no-drop restore path. A signal exit owns the transition and can use a
// live descriptor. A panic can interrupt any part of a transition, so it uses
// its own controlling tty descriptor.
static void kova_tty_restore(int fd) {
    const unsigned long epoch = __atomic_load_n(&kova_tty.epoch, __ATOMIC_ACQUIRE);
    if (!(epoch & 1)) return;
    struct termios first;
    for (size_t i = 0; i < sizeof first; i++) {
        ((unsigned char *)&first)[i] = __atomic_load_n(&kova_tty.first[i], __ATOMIC_ACQUIRE);
    }
    if (__atomic_load_n(&kova_tty.epoch, __ATOMIC_ACQUIRE) != epoch) return;
    const bool opened = fd < 0;
    if (opened) {
        do fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_CLOEXEC);
        while (fd < 0 && errno == EINTR);
        if (fd < 0) return;
    }
    // Restoration must not suspend a background process instead of ending it.
    sigset_t ttou, before;
    sigemptyset(&ttou);
    sigaddset(&ttou, SIGTTOU);
    const int masked = pthread_sigmask(SIG_BLOCK, &ttou, &before);
    (void)kova_tty_apply(fd, &first);
    if (masked == 0) pthread_sigmask(SIG_SETMASK, &before, NULL);
    if (opened) close(fd);
}

__attribute__((unused)) static void kova_tty_put_back(void) { kova_tty_restore(-1); }

#ifndef KOVA_LIBRARY
static void kova_tty_fatal_restore(void) {
    if (kova_tty_active()) kova_tty_restore(kova_tty.top->fd);
}
#endif

static void kova_tty_transition_begin(void) {
    pthread_mutex_lock(&kova_signals.lock);
#ifndef KOVA_LIBRARY
    kova_tty_signal_enter();
#endif
}

static void kova_tty_transition_end(void) {
#ifndef KOVA_LIBRARY
    kova_tty_signal_leave();
#endif
    pthread_mutex_unlock(&kova_signals.lock);
}

static void kova_tty_open_owned(void *data) {
    const int fd = kova_sys_tty_open();
    // Unlike the inherited streams, this descriptor is owned even when the
    // host left a standard stream closed. Move it before returning it.
    *(int *)data = kova_fd_above_stdio(fd);
}

// `os::tty_open(world, mut fd)`.
KOVA_RT_INLINE uint8_t kova_os_tty_open(void *world, int32_t *out, const char *at) {
    if (world != NULL) return kova_sim_tty_open(kova_sim_here(world, at), out, at);
    int fd;
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_native_active()) kova_io_borrow_call(kova_tty_open_owned, &fd, at);
    else
#endif
    kova_tty_open_owned(&fd);
    // No controlling terminal is `ENXIO`.
    if (fd < 0) return errno == ENXIO || errno == ENODEV ? 5 : kova_os_failure(errno);
    *out = fd;
    return 0;
}

// `os::tty_size(world, fd, mut columns, mut rows)`.
KOVA_RT_INLINE uint8_t kova_os_tty_size(void *world, int32_t fd, uint16_t *columns, uint16_t *rows, const char *at) {
    if (world != NULL) {
        struct kova_world *sw = kova_sim_here(world, at);
        if (!kova_sim_is_terminal(sw, kova_sim_desc(kova_sim_proc_now(sw), fd))) return 4;
        *columns = sw->columns;
        *rows = sw->rows;
        return 0;
    }
    struct winsize w;
    if (kova_control_ioctl(fd, TIOCGWINSZ, &w) != 0) return kova_os_failure(errno);
    *columns = w.ws_col;
    *rows = w.ws_row;
    return 0;
}

// The line mode `read_line` (`secret` false) and `read_secret` read in, made from `found`:
// the terminal's line discipline, with Enter a `\n` and the output's `\n` a new line, as a
// `tty::Raw` turned off; a secret neither echoed, its `\n` too, nor sent as a signal, its
// Ctrl-C ending the line as a `\n` does (`VEOL`), to be read.
__attribute__((unused)) static struct termios kova_tty_line_mode(const struct termios *found, bool secret) {
    struct termios m = *found;
    m.c_iflag |= ICRNL;
    m.c_iflag &= ~(tcflag_t)(INLCR | IGNCR);
    m.c_oflag |= OPOST | ONLCR;
    m.c_lflag |= ICANON | IEXTEN | ECHOE | ECHOK;
    if (secret) {
        m.c_lflag &= ~(tcflag_t)(ECHO | ECHONL | ISIG);
        m.c_cc[VEOL] = found->c_cc[VINTR];
    } else m.c_lflag |= ECHO | ISIG;
    return m;
}

enum kova_tty_mode { KOVA_TTY_RAW, KOVA_TTY_LINE, KOVA_TTY_SECRET };

// Read, derive and apply under the same transition. A first request which
// needs no change installs nothing. A no-op nested request still holds its
// mode if the request underneath it ends first.
static int kova_tty_begin(struct kova_tty_change *change, int fd, enum kova_tty_mode mode, cc_t *intr) {
    change->fd = -1;
    kova_tty_transition_begin();
    struct termios found = {0};
    int result;
    do result = tcgetattr(fd, &found);
    while (result != 0 && errno == EINTR);
    int e = result == 0 ? 0 : errno;
    if (e == 0) {
        if (intr != NULL) *intr = found.c_cc[VINTR];
        struct termios want = found;
        if (mode == KOVA_TTY_RAW) cfmakeraw(&want);
        else want = kova_tty_line_mode(&found, mode == KOVA_TTY_SECRET);
        const bool different = want.c_iflag != found.c_iflag || want.c_oflag != found.c_oflag ||
                               want.c_cflag != found.c_cflag || want.c_lflag != found.c_lflag ||
                               memcmp(want.c_cc, found.c_cc, sizeof want.c_cc) != 0;
        struct kova_tty_change *older = kova_tty.top;
        if (older != NULL || different) {
            if (older == NULL) {
                for (size_t i = 0; i < sizeof found; i++) {
                    __atomic_store_n(&kova_tty.first[i], ((const unsigned char *)&found)[i], __ATOMIC_RELEASE);
                }
                __atomic_add_fetch(&kova_tty.epoch, 1, __ATOMIC_RELEASE);
#ifndef KOVA_LIBRARY
                kova_tty_signal_update(true);
#endif
            }
            if (different) e = kova_tty_apply(fd, &want);
            if (e == 0) {
                *change = (struct kova_tty_change){.older = older, .before = found, .fd = fd};
                if (older != NULL) older->newer = change;
                kova_tty.top = change;
            } else if (older == NULL) {
                __atomic_add_fetch(&kova_tty.epoch, 1, __ATOMIC_RELEASE);
#ifndef KOVA_LIBRARY
                kova_tty_signal_update(false);
#endif
            }
        }
    }
    kova_tty_transition_end();
    return e;
}

static void kova_tty_end(struct kova_tty_change *change) {
    if (change->fd < 0) return;
    kova_tty_transition_begin();
    if (change->newer != NULL) {
        change->newer->before = change->before;
        change->newer->older = change->older;
    } else {
        (void)kova_tty_apply(change->fd, &change->before);
        kova_tty.top = change->older;
    }
    if (change->older != NULL) change->older->newer = change->newer;
    if (kova_tty.top == NULL) {
        __atomic_add_fetch(&kova_tty.epoch, 1, __ATOMIC_RELEASE);
#ifndef KOVA_LIBRARY
        kova_tty_signal_update(false);
#endif
    }
    kova_tty_transition_end();
}

// `os::tty_read_line(world, stop, fd, secret, longest, mut line)`: 200 at the end, 201 for a
// line too long.
KOVA_RT_INLINE uint8_t kova_os_tty_read_line(void *world, void *stop, int32_t *file, bool secret, size_t longest, kova_string *line, const char *at) {
    if (world != NULL) return kova_sim_tty_line(kova_sim_here(world, at), stop, secret, longest, line, at);
    const int fd = *file;
    enum kova_stream_wait mode;
    const uint8_t stopped = kova_stream_mode(fd, false, false, stop, &mode, at);
    if (stopped != 0) return stopped;
    for (;;) {
        struct kova_tty_change change;
        cc_t intr = _POSIX_VDISABLE;
        const int e = kova_tty_begin(&change, fd, secret ? KOVA_TTY_SECRET : KOVA_TTY_LINE, &intr);
        if (e != 0) return kova_os_failure(e);
        struct kova_bytes got = {0};
        uint8_t result = 0;
        bool too_long = false;
        bool interrupted = false;
        for (;;) {
            // Through the stop, read before each piece, as a pipe's read (`streams.h`).
            uint8_t chunk[1024];
            uint8_t undispatched = 0;
            const ssize_t n = kova_real_read(fd, chunk, sizeof chunk, mode, true, stop, &undispatched, at);
            if (undispatched != 0) {
                result = undispatched;
                break;
            }
            if (n < 0) {
                result = kova_os_failure(errno);
                break;
            }
            // Ctrl-D: the end where nothing was typed, else the line as it stands.
            if (n == 0) {
                if (got.f_count == 0 && !too_long) result = 200;
                break;
            }
            size_t k = (size_t)n;
            const bool ends = chunk[k - 1] == '\n' || (secret && intr != _POSIX_VDISABLE && chunk[k - 1] == intr);
            if (ends) {
                interrupted = chunk[k - 1] != '\n';
                k--;
            }
            if (!too_long && got.f_count + k > longest) too_long = true;
            if (!too_long) kova_put(&got, chunk, k);
            if (ends) break;
        }
        kova_tty_end(&change);
        if (interrupted) {
            kova_bytes_free(got);
#ifdef KOVA_LIBRARY
            // No fallback handler in a library. A default, unblocked SIGINT
            // ends the host here, even if an outer raw hold is still live.
            struct sigaction action;
            sigset_t mask;
            if (sigaction(SIGINT, NULL, &action) == 0 && action.sa_handler == SIG_DFL &&
                pthread_sigmask(SIG_SETMASK, NULL, &mask) == 0 && sigismember(&mask, SIGINT) == 0) {
                kova_tty_put_back();
            }
#endif
            raise(SIGINT);
            // Handled, as by a `std::Stop.on`: the line is dropped, and another read.
            const int r = kova_stop_reason(stop);
            if (r != 0) return (uint8_t)r;
            continue;
        }
        if (result != 0 || too_long) {
            kova_bytes_free(got);
            return result != 0 ? result : 201;
        }
        kova_drop_string(line);
        *line = kova_bytes_string(got);
        return 0;
    }
}

// `os::tty_raw(world, fd, mut copy, mut mode)`: raw as `cfmakeraw` makes it, every key read
// as it is pressed, none echoed or sent as a signal, and the output's `\n` left as it is.
KOVA_RT_INLINE uint8_t kova_os_tty_raw(void *world, int32_t *file, int32_t *copy, void **mode, const char *at) {
    if (world != NULL) {
        // Raw until the copy is closed: what is typed is read as it is, not echoed.
        struct kova_world *sw = kova_sim_here(world, at);
        const int32_t d = kova_sim_desc(kova_sim_proc_now(sw), *file);
        if (!kova_sim_is_terminal(sw, d)) return 4;
        sw->raw++;
        *copy = (int32_t)(3 + kova_sim_open_new(sw, KOVA_SIM_TERMINAL, 0, false, kova_clone_string(KOVA_STRING("/dev/tty", 8), at), at));
        *mode = NULL;
        return 0;
    }
    const int fd = *file;
    const int d = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    if (d < 0) return kova_os_failure(errno);
    struct kova_tty_change *change = kova_alloc(sizeof *change, at);
    const int e = kova_tty_begin(change, d, KOVA_TTY_RAW, NULL);
    if (e != 0) {
        free(change);
        kova_control_close(d);
        return kova_os_failure(e);
    }
    *copy = d;
    *mode = change;
    return 0;
}

// `os::tty_put_back(world, fd, mode)`.
KOVA_RT_INLINE void kova_os_tty_put_back(void *world, int32_t fd, void *mode, const char *at) {
    if (world != NULL) {
        struct kova_world *sw = kova_sim_here(world, at);
        sw->raw--;
        kova_os_close(world, fd, at);
        return;
    }
    (void)at;
    kova_tty_end(mode);
    free(mode);
    kova_control_close(fd);
}

// Keep terminal descriptors out of filesystem admission, even above fd 2.
KOVA_RT_INLINE void kova_os_tty_close(void *world, int32_t fd, const char *at) {
    if (world != NULL) kova_os_close(world, fd, at);
    else if (fd >= 3) kova_control_close(fd);
}
