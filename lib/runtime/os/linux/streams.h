// Linux's part of reading and writing what may wait (`os/posix/streams.h`).
#include <linux/magic.h>
#include <sys/sysmacros.h>
#include <sys/vfs.h>

#ifndef KOVA_SYS_PRIVATE_PIPE
// The libc headers expose these only under _GNU_SOURCE.
ssize_t preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags);
#ifndef RWF_NOWAIT
#define RWF_NOWAIT 8
#endif
#endif
#ifndef O_PATH
#define O_PATH 010000000
#endif

KOVA_SYS bool kova_sys_pipe_stoppable(const struct kova_stop *stop) {
    return kova_stop_until(stop) != UINT64_MAX;
}

#ifdef KOVA_INTERNAL_IO_EPOLL

// CUSE can answer TCGETS. Admit devpts and the permanent tty core
// devices, not arbitrary character devices or re-registerable tty drivers.
KOVA_SYS bool kova_sys_kernel_tty(int fd, dev_t dev) {
    struct statfs fs;
    if (fstatfs(fd, &fs) == 0 && fs.f_type == DEVPTS_SUPER_MAGIC) return true;
    if (major(dev) != 5 || minor(dev) > 2) return false;
    // A kernel built without the corresponding tty support need not reserve
    // these numbers. Read the actual sysfs link, not a path into its target.
    const int dir = open("/sys/dev/char", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return false;
    char key[] = "5:0", link[64];
    key[2] = (char)('0' + minor(dev));
    const ssize_t n = fstatfs(dir, &fs) == 0 && fs.f_type == SYSFS_MAGIC
        ? readlinkat(dir, key, link, sizeof link) : -1;
    close(dir);
    const char *const paths[] = {"../../devices/virtual/tty/tty",
        "../../devices/virtual/tty/console", "../../devices/virtual/tty/ptmx"};
    const char *want = paths[minor(dev)];
    return n == (ssize_t)strlen(want) && memcmp(link, want, (size_t)n) == 0;
}
#endif

static int kova_private_stream(int fd, int access) {
    // Only follow the kernel's fd links, not ordinary paths in a chroot
    // without procfs. Reopening can fail even when reading the original fd
    // is permitted (e.g. an inherited pipe owned by another user).
    const int dir = kova_fd_above_stdio(open("/proc/self/fd", O_PATH | O_DIRECTORY | O_CLOEXEC));
    if (dir < 0) return -1;
    struct statfs fs;
    int copy = -1;
    if (fstatfs(dir, &fs) == 0) {
        if (fs.f_type != PROC_SUPER_MAGIC) errno = EOPNOTSUPP;
        else {
            char entry[3 * sizeof(int) + 1];
            snprintf(entry, sizeof entry, "%d", fd);
            copy = kova_fd_above_stdio(openat(dir, entry, access | O_NONBLOCK | O_NOCTTY | O_CLOEXEC));
        }
    }
    const int open_error = errno;
    close(dir);
    if (copy < 0) {
        errno = open_error;
        return -1;
    }
    return copy;
}

// Readiness reserves no bytes. Use a per-call nonblocking read where the
// kernel supports it, without acquiring another reader or changing the OFD.
// Named FIFOs and older kernels need a private description; keep it only for
// this attempt, not while parked. If we can't obtain one, fail rather than
// issuing a blocking read with no way to enforce the deadline.
KOVA_SYS ssize_t kova_sys_pipe_read(int fd, void *into, size_t count, const struct kova_stop *stop, uint8_t *stopped) {
#ifndef KOVA_SYS_PRIVATE_PIPE
    const struct iovec iov = {into, count};
    const ssize_t n = preadv2(fd, &iov, 1, -1, RWF_NOWAIT);
    if (n >= 0 || (errno != EOPNOTSUPP && errno != ENOSYS)) return n;
#endif

    const int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return -1;
    const int access = flags & O_ACCMODE;
    if ((flags & O_PATH) != 0 || (access != O_RDONLY && access != O_RDWR)) {
        errno = EBADF;
        return -1;
    }

    const int reader = kova_private_stream(fd, O_RDONLY);
    if (reader < 0) return -1;
    *stopped = (uint8_t)kova_stop_reason(stop);
    const ssize_t got = *stopped == 0 ? read(reader, into, count) : -1;
    const int read_error = errno;
    close(reader);
    errno = read_error;
    return got;
}

#ifndef KOVA_SYS_PRIVATE_PIPE
ssize_t pwritev2(int fd, const struct iovec *iov, int count, off_t offset, int flags);

#define KOVA_SYS_PIPE_NOWAIT(fd, vec, n) pwritev2(fd, vec, n, -1, RWF_NOWAIT)

// Offset -1 preserves the position and O_APPEND.
static ssize_t kova_log_nowait(int fd, const uint8_t *items, size_t count) {
    const struct iovec iov = {(void *)items, count};
    return KOVA_SYS_PIPE_NOWAIT(fd, &iov, 1);
}
#else
static ssize_t kova_log_nowait(int fd, const uint8_t *items, size_t count) {
    (void)fd, (void)items, (void)count;
    errno = ENOSYS;
    return -1;
}
#endif

// A regular file that refused NOWAIT gets plain writes for the rest of this
// monotonic second. A dup2 to a full pipe in that window can block a write.
// The hint carries no other state, so relaxed atomics suffice.
KOVA_STATE uint64_t kova_log_file_until;

// The fallback has a stable descriptor for both classification and epoll
// retirement. A dup2 during a wait must not change which fd we disarm.
static ssize_t kova_log_retry(int fd, const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at, uint64_t file_until) {
    struct stat st;
    if (fstat(fd, &st) != 0) return -1;
    if (file_until && S_ISREG(st.st_mode)) __atomic_store_n(&kova_log_file_until, file_until, __ATOMIC_RELAXED);
    for (;;) {
        ssize_t n;
        if (S_ISREG(st.st_mode)) {
            // Even a first write can give EAGAIN on disk. Don't poll for space.
            n = write(fd, items, count);
            if (n < 0 && errno == EAGAIN) return -1;
        } else if (S_ISSOCK(st.st_mode)) {
            n = send(fd, items, count, MSG_DONTWAIT | MSG_NOSIGNAL);
        } else {
            n = kova_log_nowait(fd, items, count);
            if (n < 0 && (errno == EOPNOTSUPP || errno == ENOSYS || errno == EPERM || errno == EINVAL)) {
                const int flags = fcntl(fd, F_GETFL);
                if (flags < 0 || (flags & O_ACCMODE) == O_RDONLY || (flags & O_PATH)) return -1;
                if (flags & O_NONBLOCK) n = write(fd, items, count);
                else {
                    const int copy = kova_private_stream(fd, O_WRONLY);
                    if (copy < 0) return -1;
                    n = write(copy, items, count);
                    const int e = errno;
                    close(copy);
                    errno = e;
                }
            }
        }
        if (n >= 0) return n;
        if (errno == EINTR && !kova_stop_reason(stop)) continue;
        if (errno != EAGAIN || kova_stop_reason(stop)) return -1;
#ifdef KOVA_INTERNAL_IO_EPOLL
        if (kova_io_native_active()) {
            kova_io_park_fds(&fd, 1, EPOLLOUT, NULL, stop, UINT64_MAX, true, at);
            if (kova_stop_reason(stop)) return -1;
            continue;
        }
#endif
        if (kova_wait_on(&(struct kova_sys_ready){fd, POLLOUT}, 1, stop, at)) return -1;
    }
}

KOVA_SYS int64_t kova_sys_log(const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    const uint64_t until = __atomic_load_n(&kova_log_file_until, __ATOMIC_RELAXED);
    const bool file = until && kova_sys_monotonic() < until;
    const ssize_t n = file ? write(STDERR_FILENO, items, count) : kova_log_nowait(STDERR_FILENO, items, count);
    if (n >= 0) return n;
    if (errno != EAGAIN && errno != EINTR && errno != EOPNOTSUPP && errno != ENOSYS && errno != EPERM && errno != EINVAL) return -1;
    const uint64_t file_until = !file && errno == EOPNOTSUPP
        ? (kova_sys_monotonic() / 1000000000 + 1) * 1000000000 : 0;
    const int fd = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3);
    if (fd < 0) return -1;
    const ssize_t written = kova_log_retry(fd, items, count, stop, at, file_until);
    close(fd);
    return written;
}
