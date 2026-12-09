// Linux's part of reading and writing what may wait (`os/posix/streams.h`).
#include <linux/magic.h>
#include <sys/vfs.h>

// The libc headers expose these only under _GNU_SOURCE.
ssize_t preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags);
#ifndef RWF_NOWAIT
#define RWF_NOWAIT 8
#endif
#ifndef O_PATH
#define O_PATH 010000000
#endif

KOVA_SYS bool kova_sys_pipe_stoppable(const struct kova_stop *stop) {
    return kova_stop_until(stop) != UINT64_MAX;
}

#ifdef KOVA_INTERNAL_IO_EPOLL
#include <sys/sysmacros.h>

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

// Readiness reserves no bytes. Use a per-call nonblocking read where the
// kernel supports it, without acquiring another reader or changing the OFD.
// Named FIFOs and older kernels need a private description; keep it only for
// this attempt, not while parked. If we can't obtain one, fail rather than
// issuing a blocking read with no way to enforce the deadline.
KOVA_SYS ssize_t kova_sys_pipe_read(int fd, void *into, size_t count, const struct kova_stop *stop, uint8_t *stopped) {
    const struct iovec iov = {into, count};
    const ssize_t n = preadv2(fd, &iov, 1, -1, RWF_NOWAIT);
    if (n >= 0 || (errno != EOPNOTSUPP && errno != ENOSYS)) return n;

    const int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return -1;
    const int access = flags & O_ACCMODE;
    if ((flags & O_PATH) != 0 || (access != O_RDONLY && access != O_RDWR)) {
        errno = EBADF;
        return -1;
    }

    // Only follow the kernel's fd links, not ordinary paths in a chroot
    // without procfs. Reopening can fail even when reading the original fd
    // is permitted (e.g. an inherited pipe owned by another user).
    const int dir = kova_fd_above_stdio(open("/proc/self/fd", O_PATH | O_DIRECTORY | O_CLOEXEC));
    if (dir < 0) return -1;
    struct statfs fs;
    int reader = -1;
    if (fstatfs(dir, &fs) == 0) {
        if (fs.f_type != PROC_SUPER_MAGIC) errno = EOPNOTSUPP;
        else {
            char entry[3 * sizeof(int) + 1];
            snprintf(entry, sizeof entry, "%d", fd);
            reader = kova_fd_above_stdio(openat(dir, entry, O_RDONLY | O_NONBLOCK | O_CLOEXEC));
        }
    }
    const int open_error = errno;
    close(dir);
    if (reader < 0) {
        errno = open_error;
        return -1;
    }
    *stopped = (uint8_t)kova_stop_reason(stop);
    const ssize_t got = *stopped == 0 ? read(reader, into, count) : -1;
    const int read_error = errno;
    close(reader);
    errno = read_error;
    return got;
}
