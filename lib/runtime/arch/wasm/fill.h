// The WebAssembly part of `core/fill.h` and of `memmove` (`os/browser/libc.h`): the engine's own
// `memory.fill` and `memory.copy`.

#include <stddef.h>
#include <stdint.h>

// Each is a call out of the module's code, which costs more than a few stores.
#define KOVA_FILL_FAST_MIN 256
#define KOVA_MOVE_FAST_MIN 256

// Fill the `n` bytes at `d` with `byte` and return 1, or return 0 for a length that stores fill as fast.
static inline __attribute__((unused, always_inline)) int kova_fill_fast(uint8_t *d, uint8_t byte, size_t n) {
    if (n < KOVA_FILL_FAST_MIN) return 0;
    __asm__ volatile("local.get %0\nlocal.get %1\nlocal.get %2\nmemory.fill 0" : : "r"(d), "r"((int)byte), "r"(n) : "memory");
    return 1;
}

// Move the `n` bytes at `s` to `d`, which may overlap, and return 1, or return 0 as above.
static inline __attribute__((unused, always_inline)) int kova_move_fast(uint8_t *d, const uint8_t *s, size_t n) {
    if (n < KOVA_MOVE_FAST_MIN) return 0;
    __asm__ volatile("local.get %0\nlocal.get %1\nlocal.get %2\nmemory.copy 0, 0" : : "r"(d), "r"(s), "r"(n) : "memory");
    return 1;
}
