// What the runtime writes to standard error without an `io`: a panic, its trace, a leak report,
// `debug_print`. No stdio, allocation or locks, so a fault handler may write too; the write
// itself is the OS's (`kova_sys_stderr`).
#include <string.h>

// One diagnostic, zero at its start and shared by all its records, so one that standard error
// doesn't take is given up as a whole.
struct kova_diag {
    uint64_t until; // `kova_sys_stderr`'s
    bool failed;
};

// A line is one record, and so one write where it fits, though its strings aren't contiguous.
static inline void kova_diag_record(struct kova_diag *d, struct kova_sys_part *parts, size_t n) {
    if (!d->failed) d->failed = !kova_sys_stderr(parts, n, &d->until);
}

#define KOVA_DIAG_RECORD(d, ...) do { \
    struct kova_sys_part kova_parts[] = {__VA_ARGS__}; \
    kova_diag_record(d, kova_parts, sizeof kova_parts / sizeof *kova_parts); \
} while (0)

static inline struct kova_sys_part kova_diag_bytes(const void *p, size_t n) {
    return (struct kova_sys_part){p, n};
}

static inline __attribute__((unused)) struct kova_sys_part kova_diag_text(const char *s) {
    return kova_diag_bytes(s, strlen(s));
}

static inline __attribute__((unused)) void kova_diag_write(struct kova_diag *d, const void *bytes, size_t len) {
    KOVA_DIAG_RECORD(d, kova_diag_bytes(bytes, len));
}

#define KOVA_DIAG_DIGITS (3 * sizeof(size_t))

// The first digit of n, written backwards from end. Even a single bounds check can need
// four conversions: the index, the length, the line and the column.
#ifdef __wasm__
__attribute__((noinline))
#endif
static __attribute__((unused)) char *kova_diag_digits(char *end, size_t n) {
    char *p = end;
    do {
        *--p = (char)('0' + n % 10);
        n /= 10;
    } while (n != 0);
    return p;
}

static inline __attribute__((unused)) struct kova_sys_part kova_diag_uint(char buf[KOVA_DIAG_DIGITS], size_t n) {
    char *const end = buf + KOVA_DIAG_DIGITS;
    char *p = kova_diag_digits(end, n);
    return kova_diag_bytes(p, (size_t)(end - p));
}
