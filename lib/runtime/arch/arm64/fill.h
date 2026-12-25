// The arm64 part of `core/fill.h`: `dc zva`, which clears a block of 64 bytes without reading it
// from memory first, or storing it 16 bytes at a time.

#include <stddef.h>
#include <stdint.h>

// Under 8 KiB stores are as fast; at and past the first-level cache's size they take 1.3 to 2 times
// as long (Apple M4).
#define KOVA_FILL_FAST_MIN 8192

// Clear the `n` bytes at `d` and return 1, or return 0 for another `byte` than 0, a length that
// stores fill as fast, or a processor whose block isn't 64 bytes or that forbids the instruction.
static inline __attribute__((unused, always_inline)) int kova_fill_fast(uint8_t *d, uint8_t byte, size_t n) {
    if (n < KOVA_FILL_FAST_MIN || byte != 0) return 0;
    uint64_t block;
    __asm__("mrs %0, dczid_el0" : "=r"(block));
    // Bit 4 forbids it; below, the block's words of 4 bytes as a power of two.
    if ((block & 31) != 4) return 0;
    typedef uint8_t sixteen __attribute__((vector_size(16), aligned(1), may_alias));
    const sixteen zero = {0};
    // Stores clear what is left of a block at either end.
    uint8_t *const last = d + n - 64;
    for (int i = 0; i < 64; i += 16) {
        *(sixteen *)(d + i) = zero;
        *(sixteen *)(last + i) = zero;
    }
    for (uint8_t *p = d + 64 - (uintptr_t)d % 64; p < last; p += 64) __asm__ volatile("dc zva, %0" : : "r"(p) : "memory");
    return 1;
}
