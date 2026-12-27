// The last words of `os/sys.h` on POSIX systems. Each call here is one a signal handler may make.
#include <errno.h>
#include <string.h>
#include <time.h>

// `writev` takes the parts as they are.
_Static_assert(sizeof(struct kova_sys_part) == sizeof(struct iovec) &&
    offsetof(struct kova_sys_part, p) == offsetof(struct iovec, iov_base) &&
    offsetof(struct kova_sys_part, n) == offsetof(struct iovec, iov_len), "a part is an iovec");

#define KOVA_STDERR_WAIT_MS 1000

// The milliseconds left until `*until`, which the first call sets; 0 once it has passed.
static int kova_stderr_left(uint64_t *until) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return 0;
    const uint64_t now = (uint64_t)t.tv_sec * 1000 + (uint64_t)t.tv_nsec / 1000000;
    if (*until == 0) *until = now + KOVA_STDERR_WAIT_MS;
    return now < *until ? (int)(*until - now) : 0;
}

// One request where the parts fit: at most `PIPE_BUF` bytes stay whole among other writers. The
// first retry starts the time; neither progress nor `EINTR` extends it. The inherited
// descriptor's flags stay as they are.
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    for (;;) {
        while (n != 0 && parts->n == 0) { parts++; n--; }
        if (n == 0) return true;
        if (*until != 0 && !kova_stderr_left(until)) return false;
        const ssize_t wrote = n == 1 ? write(STDERR_FILENO, parts->p, parts->n)
                                     : writev(STDERR_FILENO, (const struct iovec *)(const void *)parts, (int)n);
        if (wrote > 0) {
            size_t done = (size_t)wrote;
            while (n != 0 && done >= parts->n) {
                done -= parts->n;
                parts++;
                n--;
            }
            if (n != 0) {
                parts->p = (const char *)parts->p + done;
                parts->n -= done;
            }
            continue;
        }
        if (wrote == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) return false;
        const bool interrupted = errno == EINTR;
        const int left = kova_stderr_left(until);
        if (!left) return false;
        if (interrupted) continue;
        struct pollfd fd = {.fd = STDERR_FILENO, .events = POLLOUT};
        const int ready = poll(&fd, 1, left);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || (fd.revents & (POLLERR | POLLHUP | POLLNVAL)) || !(fd.revents & POLLOUT)) return false;
    }
}

KOVA_SYS void kova_sys_note(const char *path, struct kova_sys_part text) {
    const int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) return;
    for (size_t done = 0; done < text.n;) {
        const ssize_t k = write(fd, (const char *)text.p + done, text.n - done);
        if (k <= 0) break;
        done += (size_t)k;
    }
    close(fd);
}
