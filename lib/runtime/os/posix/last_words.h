// The last words of `os/sys.h` on POSIX systems. Each call here is one a signal handler may make.
#include <errno.h>
#include <limits.h>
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

// Readiness can't reserve space. If another writer takes it just before writev, a panic
// must still abort on time. Only a fatal panic takes over the process's real-time timer
// and SIGALRM. Unblock it on the panicking thread even in a fault handler. Any thread
// may receive it, and a signal already pending isn't the timeout.
static void kova_stderr_timeout(int sig) {
    (void)sig;
    const int saved = errno;
    uint64_t until = __atomic_load_n(&kova_alarm_deadline, __ATOMIC_RELAXED);
    if (!kova_stderr_left(&until)) kova_sys_abort();
    errno = saved;
}

static bool kova_stderr_alarm(uint64_t until) {
    uint64_t expected = 0;
    if (!__atomic_compare_exchange_n(&kova_alarm_deadline, &expected, until, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED))
        return expected == until;
    struct sigaction action = {.sa_handler = kova_stderr_timeout, .sa_flags = SA_ONSTACK};
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGALRM, &action, NULL) != 0) return false;
    sigset_t only;
    sigemptyset(&only);
    sigaddset(&only, SIGALRM);
    if (pthread_sigmask(SIG_UNBLOCK, &only, NULL) != 0) return false;
    alarm(1);
    return true;
}

// A blocking pipe must not take an unbounded request even when writable. Prefer a per-call
// nonblocking write, which works even if another writer takes the space first. Where the OS
// has none, POLLOUT promises room for one atomic piece, not the whole message. It can't
// reserve that room against a concurrent writer. Never set O_NONBLOCK on the shared file.
static ssize_t kova_stderr_pipe(struct kova_sys_part *parts, size_t n, uint64_t until) {
#ifdef KOVA_SYS_PIPE_NOWAIT
    const ssize_t wrote = KOVA_SYS_PIPE_NOWAIT(STDERR_FILENO, (const struct iovec *)(const void *)parts, (int)n);
    if (wrote >= 0 || (errno != EOPNOTSUPP && errno != ENOSYS && errno != EPERM && errno != EINVAL)) return wrote;
#endif
    if (kova_panics != 0 && !kova_stderr_alarm(until)) return 0;
    struct pollfd fd = {.fd = STDERR_FILENO, .events = POLLOUT};
    const int ready = poll(&fd, 1, 0);
    if (ready <= 0) {
        if (ready == 0) errno = EAGAIN;
        return -1;
    }
    if (!(fd.revents & POLLOUT) || (fd.revents & (POLLERR | POLLHUP | POLLNVAL))) return 0;
    size_t last = 0, room = PIPE_BUF;
    while (last + 1 < n && parts[last].n < room) room -= parts[last++].n;
    const size_t full = parts[last].n;
    if (full > room) parts[last].n = room;
    const ssize_t piece = writev(STDERR_FILENO, (const struct iovec *)(const void *)parts, (int)last + 1);
    parts[last].n = full;
    return piece;
}

// The first blocking pipe attempt starts the clock; neither progress nor EINTR extends it.
KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    struct stat st;
    if (fstat(STDERR_FILENO, &st) != 0) return false;
    const int flags = S_ISFIFO(st.st_mode) ? fcntl(STDERR_FILENO, F_GETFL) : O_NONBLOCK;
    if (flags < 0) return false;
    const bool blocking = !(flags & O_NONBLOCK);
    for (;;) {
        while (n != 0 && parts->n == 0) { parts++; n--; }
        if (n == 0) return true;
        const bool first = *until == 0;
        if ((blocking || !first) && !kova_stderr_left(until)) return false;
        const ssize_t wrote = blocking ? kova_stderr_pipe(parts, n, *until)
            : n == 1 ? write(STDERR_FILENO, parts->p, parts->n)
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
