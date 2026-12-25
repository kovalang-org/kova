// A bounded read must not become blocking when procfs refuses a reopen.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>
#include <stdarg.h>
#include <sys/uio.h>

static const char site[] = "pipe read without procfs access";
static int open_error;
static unsigned reopen_attempts;
static bool no_nowait;

ssize_t __real_preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags);

int __real_open(const char *path, int flags, ...);
int __wrap_open(const char *path, int flags, ...) {
    if (strncmp(path, "/proc/self/fd", sizeof "/proc/self/fd" - 1) == 0) {
        ++reopen_attempts;
        errno = open_error;
        return -1;
    }
    if (flags & O_CREAT) {
        va_list args;
        va_start(args, flags);
        const mode_t mode = va_arg(args, mode_t);
        va_end(args);
        return __real_open(path, flags, mode);
    }
    return __real_open(path, flags);
}

// The matching path on an older kernel (named FIFOs also lack NOWAIT).
ssize_t __wrap_preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags) {
    if (!no_nowait) return __real_preadv2(fd, iov, count, offset, flags);
    errno = EOPNOTSUPP;
    return -1;
}

static void check(bool all, int error) {
    open_error = error;
    reopen_attempts = 0;
    int ends[2];
    assert(pipe(ends) == 0);
    assert(write(ends[1], "x", 1) == 1);
    assert(close(ends[1]) == 0);
    int32_t input = ends[0];
    struct kova_stop deadline = {.until = kova_sys_monotonic() + 1000000000, .due = KOVA_TIMED_OUT};
    const uint8_t expected = kova_os_failure(error);
    if (all) {
        kova_string text = {0};
        assert(kova_os_read_all(&deadline, &input, KOVA_READ_UNCLASSIFIED, 16, &text, site) == expected);
        assert(text.ptr == NULL);
    } else {
        uint8_t byte = 0;
        assert(kova_native_os_read(NULL, &deadline, &input, false, &(struct kova_native_mut_bytes){&byte, 1}, site) == -(int64_t)expected);
        assert(byte == 0);
    }
    assert(reopen_attempts == 1);
    assert(!(fcntl(input, F_GETFL) & O_NONBLOCK));
    char byte;
    assert(read(input, &byte, 1) == 1 && byte == 'x');
    assert(close(input) == 0);
}

static void check_without_reopen(void) {
    open_error = ENOENT;
    reopen_attempts = 0;
    int ends[2];
    assert(pipe(ends) == 0);
    int32_t input = ends[0];
    uint8_t byte = 0;
    struct kova_stop deadline = {.until = kova_sys_monotonic() + 100000000, .due = KOVA_TIMED_OUT};
    assert(kova_native_os_read(NULL, &deadline, &input, false, &(struct kova_native_mut_bytes){&byte, 1}, site) == -KOVA_TIMED_OUT);
    assert(reopen_attempts == 0);  // Don't acquire another reader while parked.

    const struct iovec iov = {&byte, 1};
    if (__real_preadv2(input, &iov, 1, -1, RWF_NOWAIT) < 0 && errno == EAGAIN) {
        assert(write(ends[1], "x", 1) == 1);
        deadline.until = kova_sys_monotonic() + 1000000000;
        assert(kova_native_os_read(NULL, &deadline, &input, false, &(struct kova_native_mut_bytes){&byte, 1}, site) == 1 && byte == 'x');
        assert(reopen_attempts == 0);
    }
    assert(close(input) == 0);
    assert(close(ends[1]) == 0);
}

int main(void) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, true);
    kova_io_open(&g, true, site);
    assert(kova_io_native_active());
#endif
    check_without_reopen();
    no_nowait = true;
    check(false, EACCES);
    check(true, ENOENT);
    check(true, EMFILE);
#ifdef KOVA_INTERNAL_IO_EPOLL
    kova_group_end(&g);
#endif
    kova_waiter_close();
}
