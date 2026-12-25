#include <sys/file.h>
#include <sys/ioctl.h>
#include <termios.h>

KOVA_FN bool kova_io_native_active(void); // io_native.h
struct kova_stop;

// First member of a heap job that can outlive its caller. Unlike a borrow,
// neither its inputs nor its result may point into the caller's storage.
struct kova_disk_owned {
    void (*run)(void *);
    void (*discard)(void *);
    struct kova_word_lock *lock;
    struct kova_waiter *waiter;
    const struct kova_stop *stop;
    bool done, abandoned;
};

// Zero transfers the completed job back to the caller. Otherwise the job
// cleans up even if it never ran. Defined after the wait and helper code.
static uint8_t kova_disk_until(struct kova_disk_owned *job, const struct kova_stop *stop, const char *at);

// Only the private libc boundaries below, and an OS's own after them (`KOVA_LIBC_*`). Keep path/owner logic, error
// mapping, stop checks, allocation and panic diagnostics on the caller.
// Each typed argument record is borrowed through return, including buffers
// and DIRs. The helper publishes the result and errno before the borrow ends.
#ifdef KOVA_INTERNAL_IO_EPOLL
static void kova_io_borrow_call(void (*run)(void *), void *data, const char *at);
static uint8_t kova_io_borrow_until(void (*run)(void *), void *data, const struct kova_stop *stop, const char *at);
#define KOVA_IO_ARGS(...) __VA_ARGS__
#define KOVA_LIBC_OP(kind, R, name, params, fields, init, args, jobargs) \
    struct kova_##kind##_args_##name { KOVA_IO_ARGS fields R result; }; \
    static void kova_##kind##_run_##name(void *data) { \
        struct kova_##kind##_args_##name *p = data; \
        p->result = name jobargs; \
    } \
    KOVA_FN R kova_##kind##_##name params { \
        if (!kova_io_native_active()) return name args; \
        struct kova_##kind##_args_##name p = { KOVA_IO_ARGS init }; \
        kova_io_borrow_call(kova_##kind##_run_##name, &p, "a native I/O operation"); \
        return p.result; \
    }
#else
#define KOVA_LIBC_OP(kind, R, name, params, fields, init, args, jobargs) \
    KOVA_FN R kova_##kind##_##name params { return name args; }
#endif
#define KOVA_LIBC_1(kind, R, name, A) \
    KOVA_LIBC_OP(kind, R, name, (A a), (A a;), (.a = a), (a), (p->a))
#define KOVA_LIBC_2(kind, R, name, A, B) \
    KOVA_LIBC_OP(kind, R, name, (A a, B b), (A a; B b;), (.a = a, .b = b), (a, b), (p->a, p->b))
#define KOVA_LIBC_3(kind, R, name, A, B, C) \
    KOVA_LIBC_OP(kind, R, name, (A a, B b, C c), (A a; B b; C c;), (.a = a, .b = b, .c = c), (a, b, c), (p->a, p->b, p->c))
#define KOVA_LIBC_4(kind, R, name, A, B, C, D) \
    KOVA_LIBC_OP(kind, R, name, (A a, B b, C c, D d), (A a; B b; C c; D d;), \
                 (.a = a, .b = b, .c = c, .d = d), (a, b, c, d), (p->a, p->b, p->c, p->d))
#define KOVA_LIBC_5(kind, R, name, A, B, C, D, E) \
    KOVA_LIBC_OP(kind, R, name, (A a, B b, C c, D d, E e), (A a; B b; C c; D d; E e;), \
                 (.a = a, .b = b, .c = c, .d = d, .e = e), (a, b, c, d, e), (p->a, p->b, p->c, p->d, p->e))

// No `open`: an open from the working directory is `openat(AT_FDCWD, …)`, as musl's `open`
// follows an `O_CLOEXEC` open with `fcntl(F_SETFD, FD_CLOEXEC)` (for kernels before 2.6.23), a
// second call every open would pay, and its `openat` doesn't.
KOVA_LIBC_4(disk, int, openat, int, const char *, int, mode_t)
KOVA_LIBC_1(disk, int, close, int)
KOVA_LIBC_2(disk, int, stat, const char *, struct stat *)
KOVA_LIBC_2(disk, int, access, const char *, int)
KOVA_LIBC_2(disk, int, fstat, int, struct stat *)
KOVA_LIBC_4(disk, int, fstatat, int, const char *, struct stat *, int)
KOVA_LIBC_2(disk, char *, getcwd, char *, size_t)
KOVA_LIBC_2(disk, char *, realpath, const char *, char *)
KOVA_LIBC_1(disk, DIR *, fdopendir, int) // May inspect the inode in libc.
KOVA_LIBC_1(disk, struct dirent *, readdir, DIR *)
KOVA_LIBC_1(disk, int, closedir, DIR *)
KOVA_LIBC_2(disk, int, mkdir, const char *, mode_t)
KOVA_LIBC_3(disk, int, mkdirat, int, const char *, mode_t)
KOVA_LIBC_1(disk, int, rmdir, const char *)
KOVA_LIBC_1(disk, int, unlink, const char *)
KOVA_LIBC_3(disk, int, unlinkat, int, const char *, int)
KOVA_LIBC_2(disk, int, rename, const char *, const char *)
KOVA_LIBC_4(disk, int, renameat, int, const char *, int, const char *)
KOVA_LIBC_5(disk, int, linkat, int, const char *, int, const char *, int)

static int rename_noreplace(int from_dir, const char *from, int to_dir, const char *to) {
    return KOVA_SYS_RENAME_NOREPLACE(from_dir, from, to_dir, to);
}
KOVA_LIBC_4(disk, int, rename_noreplace, int, const char *, int, const char *)

KOVA_LIBC_2(disk, int, symlink, const char *, const char *)
KOVA_LIBC_3(disk, ssize_t, readlink, const char *, char *, size_t)
KOVA_LIBC_4(disk, ssize_t, readlinkat, int, const char *, char *, size_t)
KOVA_LIBC_2(disk, int, chmod, const char *, mode_t)
KOVA_LIBC_2(disk, int, fchmod, int, mode_t)
KOVA_LIBC_2(disk, int, futimens, int, const struct timespec *)
KOVA_LIBC_4(disk, int, utimensat, int, const char *, const struct timespec *, int)
KOVA_LIBC_1(disk, char *, mkdtemp, char *)
KOVA_LIBC_4(disk, int, faccessat, int, const char *, int, int)
KOVA_LIBC_1(disk, int, fsync, int)
KOVA_LIBC_4(disk, ssize_t, pread, int, void *, size_t, off_t)
KOVA_LIBC_4(disk, ssize_t, pwrite, int, const void *, size_t, off_t)
KOVA_LIBC_2(disk, int, ftruncate, int, off_t)
KOVA_LIBC_2(disk, int, flock, int, int)

#ifdef KOVA_INTERNAL_IO_EPOLL
static bool kova_disk_is_release(void (*run)(void *), void *data) {
    return run == kova_disk_run_close || run == kova_disk_run_closedir ||
           (run == kova_disk_run_flock && ((struct kova_disk_args_flock *)data)->b == LOCK_UN);
}
#endif

KOVA_LIBC_1(control, int, close, int)
// libc may issue a tty ioctl on any supplied fd, including FUSE/CUSE devices.
KOVA_LIBC_1(control, int, isatty, int)
KOVA_LIBC_3(control, int, ioctl, int, unsigned long, struct winsize *)

// A whole disk operation, several libc calls, as one borrow: on an epoll worker
// it runs on one native helper, whose own libc calls run directly. This pays for one
// borrow per operation, not one per libc call. Unlike the boundaries above,
// the operation may allocate; a panic there keeps the caller's line and stack trace.
#ifdef KOVA_INTERNAL_IO_EPOLL
struct kova_disk_work {
    void (*run)(void *);
    void *data;
    const char *at;
#ifdef KOVA_TRACE
    struct kova_trace_jump trace;
#endif
};

static void kova_disk_work_run(void *data) {
    const struct kova_disk_work *work = data;
    // The checking heap names `kova_caller` where no trace is kept.
    const char *caller = kova_caller;
    kova_caller = work->at;
#ifdef KOVA_TRACE
    // The trace goes on from the helper's frames to the caller's (`core/trace.h`).
    struct kova_frame *outer = kova_top;
    struct kova_trace_jump jump = work->trace;
    kova_top = &jump.frame;
#endif
    work->run(work->data);
#ifdef KOVA_TRACE
    kova_top = outer;
#endif
    kova_caller = caller;
}
#endif

// The stop's reason if it came before a helper took the operation, which then never ran.
static inline uint8_t kova_disk_job(void (*run)(void *), void *data, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_native_active()) {
        struct kova_disk_work work = {.run = run, .data = data, .at = at,
#ifdef KOVA_TRACE
                                      .trace = KOVA_TRACE_HERE(),
#endif
        };
        return kova_io_borrow_until(kova_disk_work_run, &work, stop, at);
    }
#endif
    (void)stop;
    (void)at;
    run(data);
    return 0;
}

// `fd` moved past the standard streams' numbers, as `kova_native_os_open` does, since a drop leaves
// those open: the number, or -1 with `errno` set, `fd` closed either way.
KOVA_FN int kova_fd_move_above_stdio(int fd, bool disk) {
    if (fd < 0 || fd >= 3) return fd;
    const int moved = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    const int e = errno;
    if (disk) kova_disk_close(fd);
    else close(fd);
    errno = e;
    return moved;
}

KOVA_FN int kova_fd_above_stdio(int fd) {
    return kova_fd_move_above_stdio(fd, false);
}

KOVA_COLD kova_wakeup_gone(void) {
    kova_panic("a file descriptor that the runtime waits on is gone: C code closed it, or runs in a forked child", NULL);
}
