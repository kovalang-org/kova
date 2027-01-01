// A cached file is opened and read without a helper, and everything that could wait still has one.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>
#include <stdarg.h>

static const char site[] = "disk now";
#define MS 1000000ull
static const kova_string file = {(const uint8_t *)"file", 4, 0};
static const char text[] = "some bytes of a file\n";

// Opens made by the thread that asked, and by any other.
static _Thread_local bool asking;
static int own, handed;
static bool stall;
static int resume_open[2];
int __real_openat(int, const char *, int, mode_t);
int __wrap_openat(int parent, const char *path, int flags, mode_t mode) {
    __atomic_add_fetch(asking ? &own : &handed, 1, __ATOMIC_RELAXED);
    if (__atomic_load_n(&stall, __ATOMIC_RELAXED)) {
        char byte;
        assert(!asking && read(resume_open[0], &byte, 1) == 1);
    }
    return __real_openat(parent, path, flags, mode);
}

// A kernel or a sandbox without `openat2`.
static int refuse, asked;
static bool empty_only;
static struct kova_stop *cancel_open;
static int cancelled_fd;
long __real_syscall(long, ...);
long __wrap_syscall(long number, ...) {
    va_list list;
    va_start(list, number);
    long a[6];
    for (size_t i = 0; i < 6; i++) a[i] = va_arg(list, long);
    va_end(list);
    if (number == SYS_statmount && __atomic_load_n(&stall, __ATOMIC_RELAXED)) {
        errno = EINVAL;
        return -1;
    }
    if (number == SYS_openat2) {
        const uint64_t flags = *(const uint64_t *)a[2];
        if (refuse && (!empty_only || (flags & KOVA_NOW_EMPTY_PATH))) {
            asked++;
            errno = refuse;
            return -1;
        }
        const long fd = __real_syscall(number, a[0], a[1], a[2], a[3]);
        if (fd >= 0 && !(flags & O_PATH)) {
            __atomic_add_fetch(&own, 1, __ATOMIC_RELAXED);
            if (cancel_open) {
                cancelled_fd = (int)fd;
                kova_stop_cancel(cancel_open, KOVA_CANCELLED, NULL);
            }
        }
        return fd;
    }
    return __real_syscall(number, a[0], a[1], a[2], a[3], a[4], a[5]);
}

// Only the first bytes are cached.
static int part;
ssize_t __real_preadv2(int, const struct iovec *, int, off_t, int);
ssize_t __wrap_preadv2(int fd, const struct iovec *iov, int count, off_t offset, int flags) {
    if (part == -1) return __real_preadv2(fd, iov, count, offset, 0);
    if (part == 0) return __real_preadv2(fd, iov, count, offset, flags);
    if (part++ > 1) {
        errno = EAGAIN;
        return -1;
    }
    const struct iovec some = {iov->iov_base, 3};
    return __real_preadv2(fd, &some, 1, offset, flags);
}

static struct kova_stop deadline(unsigned ms) {
    return (struct kova_stop){.until = kova_sys_monotonic() + ms * MS, .due = KOVA_TIMED_OUT};
}

static int32_t open_kind(const char *name, uint8_t *kind) {
    struct kova_stop stop = deadline(5000);
    const kova_string path = KOVA_STRING(name, strlen(name));
    return kova_native_os_open(&stop, &path, 0, 0, kind, site);
}

static int32_t open_read(const char *name) {
    uint8_t kind;
    return open_kind(name, &kind);
}

static void expect_opens(int mine, int others) {
    // A timeout returns without joining the helper, which may still be in openat.
    const int here = __atomic_exchange_n(&own, 0, __ATOMIC_RELAXED);
    const int there = __atomic_exchange_n(&handed, 0, __ATOMIC_RELAXED);
    if (here != mine || there != others) {
        fprintf(stderr, "opens: %d own, %d handed over; expected %d, %d\n", here, there, mine, others);
        abort();
    }
}

static void *many(void *unused) {
    (void)unused;
    asking = true;
#ifndef KOVA_INTERNAL_IO_EPOLL
    for (int i = 0; i < 500; i++) {
        const int32_t fd = open_read("file");
        char buf[sizeof text];
        assert(fd >= 3 && read(fd, buf, sizeof buf) == sizeof text - 1 && memcmp(buf, text, sizeof text - 1) == 0);
        close(fd);
        assert(open_read("missing") == -5);
    }
    kova_waiter_close();
#endif
    return NULL;
}

int main(void) {
    kova_start_checked();
    const int out = open("file", O_WRONLY | O_CREAT | O_TRUNC, 0600);
    assert(out >= 3 && write(out, text, sizeof text - 1) == sizeof text - 1 && close(out) == 0);
    assert(symlink("file", "link") == 0 && mkdir("dir", 0700) == 0 && mkfifo("pipe", 0600) == 0);
    assert(kova_process_pipe(resume_open) == 0);
#ifdef KOVA_LIBRARY
    kova_library_enter();
#elif defined(KOVA_INTERNAL_IO_EPOLL)
    struct kova_group g;
    kova_group_open(&g, NULL, NULL, NULL, true);
    kova_io_open(&g, true, site);
#endif
    asking = true;

    // Refused: asked once, and each open has a helper.
    for (size_t i = 0; i < 3; i++) {
        refuse = (const int[]){ENOSYS, EPERM, EINVAL}[i];
        kova_now_support = KOVA_NOW_UNTRIED;
        asked = 0;
        for (int k = 0; k < 3; k++) {
            const int32_t fd = open_read("file");
            assert(fd >= 3);
            close(fd);
        }
        assert(asked == 1);
        expect_opens(0, 3);
    }
    refuse = 0;
    kova_now_support = KOVA_NOW_UNTRIED;
    const bool supported = kova_now_supported();

    uint8_t kind;
    int32_t fd = open_kind("file", &kind);
    assert(fd >= 3 && kind == KOVA_READ_SMALL_REGULAR && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    const bool local = supported && kova_now_local(fd);
    close(fd);
    if (!local) {
        expect_opens(0, 1);
        puts("not run: these files have no inline opens");
        return 0;
    }
    expect_opens(1, 0);
    empty_only = true;
    for (int i = 0; i < 3; i++) {
        refuse = (const int[]){ENOSYS, EPERM, EINVAL}[i];
        kova_now_support = KOVA_NOW_UNTRIED;
        asked = 0;
        for (int k = 0; k < 2; k++) {
            fd = open_read("file");
            assert(fd >= 3);
            close(fd);
        }
        assert(asked == 1);
        expect_opens(0, 2);
    }
    refuse = 0;
    kova_now_support = KOVA_NOW_UNTRIED;

    // The same answers through a link, for nothing, for a directory, and for a file in a path.
    char byte;
    fd = open_read("link");
    assert(fd >= 3 && read(fd, &byte, 1) == 1 && byte == text[0]);
    close(fd);
    for (int i = 0; i < 2; i++) assert(open_read("missing") == -5 && open_read("dir") == -8 && open_read("file/x") < 0);

    // A stop that came first opens nothing.
    struct kova_stop stop = {.until = UINT64_MAX};
    kova_stop_cancel(&stop, KOVA_CANCELLED, NULL);
    __atomic_store_n(&own, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&handed, 0, __ATOMIC_RELAXED);
    assert(kova_native_os_open(&stop, &file, 0, 0, &kind, site) == -KOVA_CANCELLED);
    expect_opens(0, 0);

    // A stop during the inline open wins and releases the just-opened descriptor.
    stop = deadline(5000);
    cancel_open = &stop;
    assert(kova_native_os_open(&stop, &file, 0, 0, &kind, site) == -KOVA_CANCELLED);
    cancel_open = NULL;
    expect_opens(1, 0);
    assert(fcntl(cancelled_fd, F_GETFD) < 0 && errno == EBADF);

    // A FIFO on a known device is never opened here: its other end could see that reader.
    const kova_string pipe_path = KOVA_STRING("pipe", 4);
    stop = deadline(50);
    assert(kova_native_os_open(&stop, &pipe_path, 0, 0, &kind, site) == -KOVA_TIMED_OUT);
    assert(kova_sys_monotonic() < stop.until + 950 * MS);
    expect_opens(0, 1);
    const int peer = open("pipe", O_WRONLY); // Lets the helper end.
    assert(peer >= 0);
    close(peer);

    // A cached name of a server that doesn't answer.
    __atomic_store_n(&stall, true, __ATOMIC_RELAXED);
    stop = deadline(50);
    assert(kova_native_os_open(&stop, &file, 0, 0, &kind, site) == -KOVA_TIMED_OUT);
    assert(kova_sys_monotonic() < stop.until + 950 * MS);
    __atomic_store_n(&stall, false, __ATOMIC_RELAXED);
    assert(write(resume_open[1], "x", 1) == 1);

    // A helper goes on where a part of a read ended.
    fd = open_kind("file", &kind);
    for (int whole = 0; whole < 2; whole++) {
        assert(lseek(fd, 0, SEEK_SET) == 0);
        part = 1;
        struct kova_stop wait = deadline(5000);
        kova_string got = {0};
        if (whole) assert(kova_os_read_all(&wait, &fd, kind, 1000, &got, site) == 0 && got.len == sizeof text - 1 && memcmp(got.ptr, text, got.len) == 0);
        else {
            uint8_t buf[sizeof text];
            size_t done = 0;
            for (int64_t n; (n = kova_real_file_read(&wait, fd, true, buf + done, sizeof buf - done, site)) != 0; done += (size_t)n) assert(n > 0);
            assert(done == sizeof text - 1 && memcmp(buf, text, done) == 0);
        }
        part = 0;
        kova_drop_string(&got);
    }
    close(fd);

#ifdef KOVA_INTERNAL_IO_EPOLL
    // Writes, a pipe that fills up among them, and a file's position after them.
    const int32_t to = open("out", O_RDWR | O_CREAT | O_TRUNC | O_APPEND, 0600);
    struct kova_stop wait = deadline(5000);
    for (int i = 0; i < 3; i++) {
        assert(lseek(to, 0, SEEK_SET) == 0);
        assert(kova_stream_write(&wait, to, (const uint8_t *)text, sizeof text - 1, KOVA_WRITE_FILE, site) == 0);
    }
    assert(lseek(to, 0, SEEK_CUR) == 3 * (off_t)(sizeof text - 1));
    // Positioned reads and prints count toward the same turn. Stand in for a file system
    // with cached reads even when the test directory is on tmpfs.
    int ends[2];
    assert(kova_process_pipe(ends) == 0);
    part = -1;
    const unsigned before = kova_io_disk_calls;
    for (int i = 0; i < 8; i++) {
        uint8_t b;
        assert(kova_real_read_exact_at(&wait, to, 2, &b, 1, site) == 0 && b == text[2]);
        assert(kova_stream_write(&wait, ends[1], &b, 1, KOVA_WRITE_STDOUT, site) == 0);
        assert(read(ends[0], &byte, 1) == 1 && byte == text[2]);
    }
    assert(kova_io_disk_calls == before + 16);
    assert(lseek(to, 0, SEEK_CUR) == 3 * (off_t)(sizeof text - 1));
    part = 0;
    close(to);
    static uint8_t much[1 << 20];
    wait = deadline(50);
    assert(kova_stream_write(&wait, ends[1], much, sizeof much, KOVA_WRITE_FILE, site) == KOVA_TIMED_OUT);
    // The original (blocking) description is shared with another writer. A full pipe must
    // not turn the retry into a blocking write, or set O_NONBLOCK behind the writer's back.
    const int flags = fcntl(ends[1], F_GETFL);
    wait = deadline(50);
    assert(kova_stream_write(&wait, ends[1], much, PIPE_BUF, KOVA_WRITE_STDOUT, site) == KOVA_TIMED_OUT);
    wait = deadline(50);
    assert(kova_stream_write(&wait, ends[1], much, sizeof much, KOVA_WRITE_STDOUT, site) == KOVA_TIMED_OUT);
    assert(fcntl(ends[1], F_GETFL) == flags);
    close(ends[0]);
    close(ends[1]);
    kova_group_end(&g);
#endif
    pthread_t threads[8];
#ifndef KOVA_LIBRARY
    for (size_t i = 0; i < 8; i++) assert(pthread_create(&threads[i], NULL, many, NULL) == 0);
    for (size_t i = 0; i < 8; i++) assert(pthread_join(threads[i], NULL) == 0);
#else
    (void)threads;
    many(NULL);
    kova_library_leave();
#endif
    kova_waiter_close();
    return 0;
}
