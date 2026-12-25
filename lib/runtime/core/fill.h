// `memset` for a written static program (`object.c`), which takes it from the bundle's
// `libcompiler_rt.a` otherwise: Zig's stores 16 bytes at a time, on arm64 one store a loop. To 64
// bytes, stores that overlap; past that, 64 bytes a loop from the first aligned block, with the
// last 64 stored on their own; and the processor's own way of filling
// (`arch/<processor>/fill.h`) at the lengths where it is faster. Each store touches only bytes of
// the range. Self-contained: `core/fill_test.c` compiles it with the processor's file alone.

#include <stddef.h>
#include <stdint.h>

// The C compiler would see a loop that stores one byte value as a call of `memset`, which in its
// own body calls itself: `KOVA_FILL_FN` keeps it from. Unaligned stores, through types that
// alias anything.
#if defined(__has_attribute)
#if __has_attribute(no_builtin)
#define KOVA_FILL_FN __attribute__((unused, no_builtin))
#endif
#endif
#ifndef KOVA_FILL_FN
#define KOVA_FILL_FN __attribute__((unused))
#endif
typedef uint8_t kova_fill_16 __attribute__((vector_size(16), aligned(1), may_alias));
typedef uint32_t kova_fill_4 __attribute__((aligned(1), may_alias));

static inline KOVA_FILL_FN __attribute__((always_inline)) kova_fill_16 kova_fill_block(uint8_t b) {
    return (kova_fill_16){b, b, b, b, b, b, b, b, b, b, b, b, b, b, b, b};
}

static inline KOVA_FILL_FN __attribute__((always_inline)) void kova_fill(void *to, uint8_t byte, size_t n) {
    uint8_t *d = to;
    if (n >= 16) {
        const kova_fill_16 block = kova_fill_block(byte);
        uint8_t *const last = d + n - 16;
        *(kova_fill_16 *)d = block;
        if (n > 64) {
            if (kova_fill_fast(d, byte, n)) return;
            // From the first multiple of 16 past `d`, which the store above reaches.
            for (uint8_t *p = d + 16 - (uintptr_t)d % 16; p < last - 48; p += 64) {
                *(kova_fill_16 *)p = block;
                *(kova_fill_16 *)(p + 16) = block;
                *(kova_fill_16 *)(p + 32) = block;
                *(kova_fill_16 *)(p + 48) = block;
            }
            *(kova_fill_16 *)(last - 48) = block;
            *(kova_fill_16 *)(last - 32) = block;
            *(kova_fill_16 *)(last - 16) = block;
            *(kova_fill_16 *)last = block;
            return;
        }
        // Two blocks from each end, or, under 32 bytes, one from each end, stored twice.
        const size_t step = n < 32 ? 0 : 16;
        *(kova_fill_16 *)(d + step) = block;
        *(kova_fill_16 *)(last - step) = block;
        *(kova_fill_16 *)last = block;
    } else if (n >= 4) {
        // The same with words: two from each end, or, under 8 bytes, one.
        const uint32_t word = byte * UINT32_C(0x01010101);
        uint8_t *const last = d + n - 4;
        const size_t step = n < 8 ? 0 : 4;
        *(kova_fill_4 *)d = word;
        *(kova_fill_4 *)(d + step) = word;
        *(kova_fill_4 *)(last - step) = word;
        *(kova_fill_4 *)last = word;
    } else if (n != 0) {
        d[0] = byte;
        d[n / 2] = byte;
        d[n - 1] = byte;
    }
}
