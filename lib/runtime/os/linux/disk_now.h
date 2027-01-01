// RESOLVE_CACHED covers the name lookup, not the open. Pin the name with O_PATH, check the
// mount before asking even for the type (a server can stall getattr), then open that very inode.
// A second lookup could find a FIFO or device instead. Android filters unknown system calls.
#ifndef KOVA_SYS_PRIVATE_PIPE
#define KOVA_DISK_NOW 1
#include <linux/magic.h>
#include <sys/sysmacros.h>

ssize_t preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags);
ssize_t pwritev2(int fd, const struct iovec *iov, int count, off_t offset, int flags);
#ifndef RWF_NOWAIT
#define RWF_NOWAIT 8
#endif
#ifndef AT_EMPTY_PATH
#define AT_EMPTY_PATH 0x1000
#endif
#ifndef STATX_TYPE
#define STATX_TYPE 1U
#endif
#ifndef SYS_openat2
#define SYS_openat2 437
#endif
#ifndef SYS_statmount
#define SYS_statmount 457
#endif
#ifndef O_PATH
#define O_PATH 010000000
#endif
#define KOVA_NOW_CACHED 0x20 // RESOLVE_CACHED
#define KOVA_NOW_EMPTY_PATH (1 << 26) // O_EMPTYPATH

static int kova_now_openat2(int parent, const char *path, int flags, uint64_t resolve) {
    const struct { uint64_t flags, mode, resolve; } how = {(uint64_t)(unsigned)flags, 0, resolve};
    // A host or C code can leave a standard stream closed even after program start.
    return kova_fd_above_stdio((int)syscall(SYS_openat2, parent, path, &how, sizeof how));
}

// STATMOUNT_BY_FD reads the mount's own superblock type. Neither fstatfs nor statx with
// AT_STATX_DONT_SYNC promises not to call a server. Device numbers can be reused after unmount.
static uint64_t kova_now_mount(int fd) {
    const struct { uint32_t size, fd; uint64_t id, mask, ns; } req = {32, (uint32_t)fd, 0, 1, 0};
    struct { uint32_t size, opts; uint64_t mask, dev, magic, rest[60]; } st;
    if (syscall(SYS_statmount, &req, &st, sizeof st, 1) != 0 || !(st.mask & 1)) return 0;
    return st.magic;
}

// Probe on /, not a program file: its permissions or a detached mount say nothing about support.
// Concurrent first callers may both ask. There is no other state to publish.
enum { KOVA_NOW_UNTRIED, KOVA_NOW_WORKS, KOVA_NOW_REFUSED };
KOVA_STATE int kova_now_support;
static bool kova_now_supported(void) {
    int support = __atomic_load_n(&kova_now_support, __ATOMIC_RELAXED);
    if (support == KOVA_NOW_UNTRIED) {
        // A print can be the first caller. If C left a gap, another print could
        // inspect our probe between openat2 and moving it. Defer until all three
        // streams are back rather than caching a refusal by the kernel.
        for (int fd = 0; fd < 3; fd++) if (fcntl(fd, F_GETFD) < 0) return false;
        const int flags = O_PATH | O_CLOEXEC;
        const int root = kova_now_openat2(AT_FDCWD, "/", flags, KOVA_NOW_CACHED);
        if (root < 0 && (errno == EAGAIN || errno == EINTR)) return false;
        const int copy = root >= 0 && kova_now_mount(root) ? kova_now_openat2(root, "", flags | KOVA_NOW_EMPTY_PATH, 0) : -1;
        if (copy >= 0) close(copy);
        if (root >= 0) close(root);
        support = copy >= 0 ? KOVA_NOW_WORKS : KOVA_NOW_REFUSED;
        __atomic_store_n(&kova_now_support, support, __ATOMIC_RELAXED);
    }
    return support == KOVA_NOW_WORKS;
}

static bool kova_now_local(int fd) {
    switch (kova_now_mount(fd)) {
    case EXT4_SUPER_MAGIC:
    case BTRFS_SUPER_MAGIC:
    case XFS_SUPER_MAGIC:
    case F2FS_SUPER_MAGIC:
    case TMPFS_MAGIC:
        return true;
    default:
        return false;
    }
}

// Avoid loading a key or a verity tree at open. O_NONBLOCK below declines a conflicting lease;
// advisory locks don't affect open. A fanotify permission listener can still hold the open.
static int kova_now_find(int parent, const char *path, int flags) {
    if (kova_now_supported()) {
        const int fd = kova_now_openat2(parent, path, O_PATH | O_CLOEXEC | (flags & (O_NOFOLLOW | O_DIRECTORY)), KOVA_NOW_CACHED);
        if (fd < 0) {
            if (errno == ENOENT || errno == ENOTDIR) return -1;
        } else {
            // Use the kernel layout directly: linux/stat.h can redefine libc's struct statx.
            struct kova_statx {
                uint32_t mask, blksize;
                uint64_t stx_attributes;
                uint32_t nlink, uid, gid;
                uint16_t stx_mode, spare;
                uint64_t rest[28];
            } st;
            _Static_assert(sizeof st == 256, "statx size");
            _Static_assert(offsetof(struct kova_statx, stx_attributes) == 8, "statx attributes");
            _Static_assert(offsetof(struct kova_statx, stx_mode) == 28, "statx mode");
            if (kova_now_local(fd) && syscall(SYS_statx, fd, "", AT_EMPTY_PATH, STATX_TYPE, &st) == 0 &&
                !(st.stx_attributes & (0x800 | 0x100000)) && // STATX_ATTR_ENCRYPTED | STATX_ATTR_VERITY
                (S_ISREG(st.stx_mode) || S_ISDIR(st.stx_mode))) return fd;
            close(fd);
        }
    }
    errno = EAGAIN;
    return -1;
}

KOVA_SYS int kova_disk_open_now(int parent, const char *path, int flags) {
    const int found = kova_now_find(parent, path, flags);
    if (found < 0) return -1;
    const int fd = kova_now_openat2(found, "", (flags & ~O_NOFOLLOW) | KOVA_NOW_EMPTY_PATH | O_NONBLOCK | O_CLOEXEC, 0);
    close(found);
    if (fd < 0) errno = EAGAIN; // Let the ordinary open report its own error.
    return fd;
}

#ifdef KOVA_INTERNAL_IO_EPOLL
#define KOVA_NOW_BYTES ((size_t)256 << 10)

static bool kova_now_holds(int fd) {
    return kova_now_supported() && kova_now_local(fd);
}

static bool kova_now_read(int fd, void *into, size_t count, off_t offset, ssize_t *n) {
    // An inherited descriptor may share a position lock with a blocked reader in another process.
    if (fd < 3 || count > KOVA_NOW_BYTES || !kova_now_holds(fd)) return false;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) return false;
    const struct iovec iov = {into, count};
    *n = preadv2(fd, &iov, 1, offset, RWF_NOWAIT);
    return *n >= 0;
}

// A regular write can wait for allocation or dirty-page throttling. Try only a pipe or /dev/null.
// A pipe's room can disappear at any moment: NOWAIT on the transfer, never a change to its flags.
static bool kova_now_write(int fd, const void *from, size_t count, ssize_t *n) {
    if (!kova_now_supported()) return false;
    const bool pipe = fcntl(fd, 1032 /* F_GETPIPE_SZ */) >= 0;
    if (!pipe) {
        struct stat st;
        if (!kova_now_local(fd) || fstat(fd, &st) != 0 || !S_ISCHR(st.st_mode) || st.st_rdev != makedev(1, 3)) return false;
    }
    const struct iovec iov = {(void *)from, count};
    *n = pwritev2(fd, &iov, 1, -1, RWF_NOWAIT);
    // On a full pipe the stream loop parks beside its stop, not in a helper's blocking write.
    return *n >= 0 || (pipe && (errno == EAGAIN || errno == EINTR));
}

static bool kova_now_stat(const char *path, struct stat *st, int *result) {
    const int fd = kova_now_find(AT_FDCWD, path, 0);
    if (fd < 0 && errno == EAGAIN) return false;
    *result = fd < 0 ? -1 : fstat(fd, st);
    if (fd >= 0) close(fd);
    return true;
}
#endif
#endif
