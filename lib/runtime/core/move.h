// `memmove` and `memcpy` for a written static program (`object.c`), which take them from the
// bundle's `libcompiler_rt.a` otherwise: Zig's x86-64 `memmove` holds a copy of 17 to 64 bytes
// on the stack on its way, and its arm64 `memcpy` moves 16 bytes a loop. Every load of a move
// comes before a store it could overlap, so one body serves both: to 16 bytes, two words that
// overlap; to 64, two or four 16-byte blocks; past that, 64 bytes a loop, forward unless the
// destination starts inside the source, with the 64 bytes the loop ends on (or starts from)
// held from the start. Each load and store touches only bytes of the two ranges.
// Self-contained: `core/move_test.c` compiles it alone.

#include <stddef.h>
#include <stdint.h>

// The C compiler would see a loop that moves bytes as a call of `memmove` or `memcpy`, which in
// their own bodies calls themselves: `KOVA_MOVE_FN` keeps it from. Unaligned accesses, through
// types that alias anything.
#if defined(__has_attribute)
#if __has_attribute(no_builtin)
#define KOVA_MOVE_FN __attribute__((unused, no_builtin))
#endif
#endif
#ifndef KOVA_MOVE_FN
#define KOVA_MOVE_FN __attribute__((unused))
#endif
typedef uint8_t kova_move_16 __attribute__((vector_size(16), aligned(1), may_alias));
typedef uint64_t kova_move_8 __attribute__((aligned(1), may_alias));
typedef uint32_t kova_move_4 __attribute__((aligned(1), may_alias));

static inline KOVA_MOVE_FN __attribute__((always_inline)) void kova_move(void *to, const void *from, size_t n) {
    uint8_t *d = to;
    const uint8_t *s = from;
    if (n <= 16) {
        if (n >= 8) {
            const uint64_t a = *(const kova_move_8 *)s, b = *(const kova_move_8 *)(s + n - 8);
            *(kova_move_8 *)d = a;
            *(kova_move_8 *)(d + n - 8) = b;
        } else if (n >= 4) {
            const uint32_t a = *(const kova_move_4 *)s, b = *(const kova_move_4 *)(s + n - 4);
            *(kova_move_4 *)d = a;
            *(kova_move_4 *)(d + n - 4) = b;
        } else if (n != 0) {
            const uint8_t a = s[0], b = s[n / 2], c = s[n - 1];
            d[0] = a;
            d[n / 2] = b;
            d[n - 1] = c;
        }
        return;
    }
    if (n <= 32) {
        const kova_move_16 a = *(const kova_move_16 *)s, b = *(const kova_move_16 *)(s + n - 16);
        *(kova_move_16 *)d = a;
        *(kova_move_16 *)(d + n - 16) = b;
        return;
    }
    if (n <= 64) {
        const kova_move_16 a = *(const kova_move_16 *)s, b = *(const kova_move_16 *)(s + 16);
        const kova_move_16 c = *(const kova_move_16 *)(s + n - 32), e = *(const kova_move_16 *)(s + n - 16);
        *(kova_move_16 *)d = a;
        *(kova_move_16 *)(d + 16) = b;
        *(kova_move_16 *)(d + n - 32) = c;
        *(kova_move_16 *)(d + n - 16) = e;
        return;
    }
    // Forward when the destination starts before the source or past its end: a store then
    // lands only on source bytes already loaded.
    if ((uintptr_t)d - (uintptr_t)s >= n) {
        const uint8_t *t = s + n - 64;
        const kova_move_16 t0 = *(const kova_move_16 *)t, t1 = *(const kova_move_16 *)(t + 16);
        const kova_move_16 t2 = *(const kova_move_16 *)(t + 32), t3 = *(const kova_move_16 *)(t + 48);
        for (size_t i = 0; n - i > 64; i += 64) {
            const kova_move_16 a = *(const kova_move_16 *)(s + i), b = *(const kova_move_16 *)(s + i + 16);
            const kova_move_16 c = *(const kova_move_16 *)(s + i + 32), e = *(const kova_move_16 *)(s + i + 48);
            *(kova_move_16 *)(d + i) = a;
            *(kova_move_16 *)(d + i + 16) = b;
            *(kova_move_16 *)(d + i + 32) = c;
            *(kova_move_16 *)(d + i + 48) = e;
        }
        uint8_t *u = d + n - 64;
        *(kova_move_16 *)u = t0;
        *(kova_move_16 *)(u + 16) = t1;
        *(kova_move_16 *)(u + 32) = t2;
        *(kova_move_16 *)(u + 48) = t3;
        return;
    }
    const kova_move_16 h0 = *(const kova_move_16 *)s, h1 = *(const kova_move_16 *)(s + 16);
    const kova_move_16 h2 = *(const kova_move_16 *)(s + 32), h3 = *(const kova_move_16 *)(s + 48);
    for (size_t i = n; i > 64; i -= 64) {
        const kova_move_16 a = *(const kova_move_16 *)(s + i - 64), b = *(const kova_move_16 *)(s + i - 48);
        const kova_move_16 c = *(const kova_move_16 *)(s + i - 32), e = *(const kova_move_16 *)(s + i - 16);
        *(kova_move_16 *)(d + i - 16) = e;
        *(kova_move_16 *)(d + i - 32) = c;
        *(kova_move_16 *)(d + i - 48) = b;
        *(kova_move_16 *)(d + i - 64) = a;
    }
    *(kova_move_16 *)d = h0;
    *(kova_move_16 *)(d + 16) = h1;
    *(kova_move_16 *)(d + 32) = h2;
    *(kova_move_16 *)(d + 48) = h3;
}
