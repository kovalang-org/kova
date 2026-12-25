// Force another reader to take the ready byte between poll and read.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>
#include <sys/uio.h>

ssize_t __real_read(int fd, void *buf, size_t count);
ssize_t __real_preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags);

static const char site[] = "pipe read after lost readiness";
static int competitor = -1;
static ino_t pipe_inode;
static int writer;
static bool stolen, refill, nowait;

static bool steal(int fd) {
    struct stat st;
    // Exclude the epoll workers' wake fds before touching fixture state.
    if (fstat(fd, &st) != 0 || !S_ISFIFO(st.st_mode)) return false;
    if (competitor < 0 || st.st_ino != pipe_inode || stolen) return false;
    assert(!(fcntl(competitor, F_GETFL) & O_NONBLOCK));
    char byte;
    assert(__real_read(competitor, &byte, 1) == 1 && byte == 'x');
    stolen = true;
    return true;
}

static void lost(ssize_t n) {
    assert(n == -1 && errno == EAGAIN);
    if (refill) {
        assert(write(writer, "y", 1) == 1);
        assert(close(writer) == 0);
        writer = -1;
    }
    errno = EAGAIN;
}

ssize_t __wrap_read(int fd, void *buf, size_t count) {
    const bool took = steal(fd);
    const ssize_t n = __real_read(fd, buf, count);
    if (took) lost(n);
    return n;
}

ssize_t __wrap_preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags) {
    // If NOWAIT isn't supported, steal before the fallback read instead.
    const bool took = nowait && steal(fd);
    const ssize_t n = __real_preadv2(fd, iov, count, offset, flags);
    if (took) lost(n);
    return n;
}

static void check(bool all, bool replace_byte, const char *fifo) {
    int ends[2];
    if (fifo != NULL) {
        assert(mkfifo(fifo, 0600) == 0);
        ends[0] = open(fifo, O_RDONLY | O_NONBLOCK);
        assert(ends[0] >= 0);
        // Linux suppresses HUP until this descriptor has seen a writer.
        struct kova_stop deadline = {.until = kova_sys_monotonic() + 100000000, .due = KOVA_TIMED_OUT};
        int32_t fd = ends[0];
        uint8_t byte;
        assert(kova_native_os_read(NULL, &deadline, &fd, false, &(struct kova_native_mut_bytes){&byte, 1}, site) == -KOVA_TIMED_OUT);
        ends[1] = open(fifo, O_WRONLY);
        assert(ends[1] >= 0);
        assert(fcntl(ends[0], F_SETFL, 0) == 0);
        assert(unlink(fifo) == 0);
    } else assert(pipe(ends) == 0);
    int32_t input = ends[0];
    writer = ends[1];
    competitor = dup(input);
    assert(competitor >= 0);
    struct stat st;
    assert(fstat(competitor, &st) == 0);
    pipe_inode = st.st_ino;
    stolen = false;
    refill = replace_byte;
    char unused;
    const struct iovec empty = {&unused, 1};
    nowait = __real_preadv2(input, &empty, 1, -1, RWF_NOWAIT) < 0 && errno == EAGAIN;
    assert(write(writer, "x", 1) == 1);

    struct kova_stop deadline = {.until = kova_sys_monotonic() + (refill ? 1000000000 : 100000000), .due = KOVA_TIMED_OUT};
    struct kova_stop inherited = {.until = UINT64_MAX, .parent = &deadline};
    if (all) {
        kova_string text = {0};
        const uint8_t result = kova_os_read_all(&inherited, &input, KOVA_READ_UNCLASSIFIED, 16, &text, site);
        assert(result == (refill ? 0 : KOVA_TIMED_OUT));
        if (refill) assert(text.len == 1 && text.ptr[0] == 'y');
        else assert(text.ptr == NULL);
        kova_drop_string(&text);
    } else {
        uint8_t byte = 0;
        const int64_t n = kova_native_os_read(NULL, &inherited, &input, false, &(struct kova_native_mut_bytes){&byte, 1}, site);
        assert(n == (refill ? 1 : -KOVA_TIMED_OUT));
        assert(byte == (refill ? 'y' : 0));
    }
    assert(stolen);
    assert(!(fcntl(input, F_GETFL) & O_NONBLOCK));
    if (writer >= 0) assert(close(writer) == 0);
    assert(close(competitor) == 0);
    competitor = -1;
    assert(close(input) == 0);
}

int main(int argc, const char *const *argv) {
    assert(argc == 2);
#ifdef KOVA_INTERNAL_IO_EPOLL
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, true);
    kova_io_open(&g, true, site);
    assert(kova_io_native_active());
#endif
    check(true, false, NULL);
    check(false, false, NULL);
    check(true, true, NULL);
    check(false, true, NULL);
    check(false, false, argv[1]);
    check(true, true, argv[1]);
#ifdef KOVA_INTERNAL_IO_EPOLL
    kova_group_end(&g);
#endif
    kova_waiter_close();
}
