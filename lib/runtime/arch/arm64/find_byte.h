// The runtime's byte search, under `os::find_byte` and `os::find` of one byte (`core.h`): the C
// library's `memchr` on arm64, until a NEON search like x86-64's SSE2 one is measured.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

// The index of the first `b` in the `count` bytes at `items`, or `count` when there is none.
// `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b) {
    if (count == 0) return 0;
    const uint8_t *p = memchr(items, b, count);
    return p == NULL ? count : (size_t)(p - items);
}
