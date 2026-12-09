#ifndef KOVA_DIAGNOSTIC_H
#define KOVA_DIAGNOSTIC_H

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

// For stderr without an io, including on an alternate signal stack: no stdio,
// allocation, locks, or changes to the inherited descriptor's flags. Share a
// zero-initialized state across all fragments of a diagnostic. The first retry
// starts a single budget; neither progress nor EINTR extends it.
struct kova_diag {
    uint64_t deadline_ms;
    bool failed;
};

#define KOVA_DIAG_WAIT_MS 1000

static inline int kova_diag_remaining(struct kova_diag *d) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return 0;
    const uint64_t now = (uint64_t)t.tv_sec * 1000 + (uint64_t)t.tv_nsec / 1000000;
    if (d->deadline_ms == 0) d->deadline_ms = now + KOVA_DIAG_WAIT_MS;
    return now < d->deadline_ms ? (int)(d->deadline_ms - now) : 0;
}

// Keep each line in one OS request when it fits, even when its strings aren't
// contiguous. In particular a line <= PIPE_BUF stays atomic with other writers.
// writev is async-signal-safe like write; no scratch buffer sized by the message.
static inline void kova_diag_record(struct kova_diag *d, struct iovec *v, int count) {
    while (!d->failed) {
        while (count != 0 && v->iov_len == 0) { v++; count--; }
        if (count == 0) return;
        if (d->deadline_ms != 0 && !kova_diag_remaining(d)) break;
        const ssize_t n = count == 1 ? write(STDERR_FILENO, v->iov_base, v->iov_len)
                                     : writev(STDERR_FILENO, v, count);
        if (n > 0) {
            size_t done = (size_t)n;
            while (count != 0 && done >= v->iov_len) {
                done -= v->iov_len;
                v++;
                count--;
            }
            if (count != 0) {
                v->iov_base = (char *)v->iov_base + done;
                v->iov_len -= done;
            }
            continue;
        }
        if (n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) break;
        const bool interrupted = errno == EINTR;
        const int remaining = kova_diag_remaining(d);
        if (!remaining) break;
        if (interrupted) continue;
        struct pollfd fd = {.fd = STDERR_FILENO, .events = POLLOUT};
        const int ready = poll(&fd, 1, remaining);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || (fd.revents & (POLLERR | POLLHUP | POLLNVAL)) || !(fd.revents & POLLOUT)) break;
    }
    d->failed = true;
}

#define KOVA_DIAG_RECORD(d, ...) do { \
    struct iovec kova_parts[] = {__VA_ARGS__}; \
    kova_diag_record(d, kova_parts, sizeof kova_parts / sizeof *kova_parts); \
} while (0)

static inline struct iovec kova_diag_bytes(const void *p, size_t n) {
    return (struct iovec){.iov_base = (void *)p, .iov_len = n};
}

static inline __attribute__((unused)) struct iovec kova_diag_text(const char *s) {
    return kova_diag_bytes(s, strlen(s));
}

static inline __attribute__((unused)) void kova_diag_write(struct kova_diag *d, const void *bytes, size_t len) {
    KOVA_DIAG_RECORD(d, kova_diag_bytes(bytes, len));
}

#define KOVA_DIAG_DIGITS (3 * sizeof(size_t))
static inline __attribute__((unused)) struct iovec kova_diag_uint(char buf[KOVA_DIAG_DIGITS], size_t n) {
    char *const end = buf + KOVA_DIAG_DIGITS;
    char *p = end;
    do {
        *--p = '0' + n % 10;
        n /= 10;
    } while (n != 0);
    return kova_diag_bytes(p, (size_t)(end - p));
}

#endif
