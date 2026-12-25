// The x86-64 part of `core/fill.h`: `rep stosq`, whose microcode stores 32 or 64 bytes at a time
// on processors whose code here, built for every x86-64, can store only 16.

#include <stddef.h>
#include <stdint.h>

// It takes about 35 cycles to start: on AMD's Zen 4 it passes 16-byte stores at about 1 KiB. A
// processor that makes two such stores a cycle (Intel from Ice Lake on) earns that back later, so
// it starts at 2 KiB, as glibc's does. Up to 32 KiB, the smallest first-level cache of them all:
// past that, published figures for Intel's Skylake servers have `rep` take 1.3 to 1.4 times as long
// as vector stores until about 1 MiB. Zen 4 would gain there too, about 2 times.
#define KOVA_FILL_FAST_MIN 2048
#define KOVA_FILL_FAST_MAX 32768

// Fill the `n` bytes at `d` with `byte` and return 1, or return 0 for a length
// that 16-byte stores fill as fast. The direction flag is clear on entry to any function (the
// System V ABI), so it counts up.
static inline __attribute__((unused, always_inline)) int kova_fill_fast(uint8_t *d, uint8_t byte, size_t n) {
    if (n - KOVA_FILL_FAST_MIN > KOVA_FILL_FAST_MAX - KOVA_FILL_FAST_MIN) return 0;
    const uint64_t word = byte * UINT64_C(0x0101010101010101);
    typedef uint64_t two __attribute__((vector_size(16), aligned(1), may_alias));
    const two block = {word, word};
    // It is fastest from a multiple of 64: the four blocks before it fill what that skips, and the
    // last block what is left of a word at the end.
    for (int i = 0; i < 64; i += 16) *(two *)(d + i) = block;
    *(two *)(d + n - 16) = block;
    uint64_t *p = (uint64_t *)((uintptr_t)(d + 64) & ~(uintptr_t)63);
    // A fault on a page the kernel hasn't given yet costs `rep` about 400 cycles more than a store:
    // touch each page first.
    for (uint8_t *q = (uint8_t *)p; q < d + n; q += 4096) *(volatile uint8_t *)q = byte;
    size_t words = (size_t)(d + n - (uint8_t *)p) / 8;
    __asm__ volatile("rep stosq" : "+D"(p), "+c"(words) : "a"(word) : "memory");
    return 1;
}
