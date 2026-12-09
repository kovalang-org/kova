#include <stdbool.h>
#include <stdint.h>

// C records aligned past the 16 bytes SysV starts a frame at, with tail padding.
struct __attribute__((aligned(32))) w32 { uint64_t n; uint32_t tag; };
struct __attribute__((aligned(64))) w64 { uint64_t n; uint8_t tag; };
struct __attribute__((aligned(8192))) wpage { uint64_t n; };

// True when `p` starts at a multiple of the record's alignment and holds `n`.
bool w32_at(const struct w32 *p, uint64_t n);
bool w64_at(const struct w64 *p, uint64_t n);
bool wpage_at(const struct wpage *p, uint64_t n);
// True when `b` is the item right after `a` in a C array of the record.
bool w64_next(const struct w64 *a, const struct w64 *b);
// True when every byte, padding included, is zero.
bool w64_zero(const struct w64 *p);
bool wpage_zero(const struct wpage *p);
// Sets `n` and `tag` through the address Kova gives; false if it is off its alignment.
bool w64_fill(struct w64 *p, uint64_t n, uint8_t tag);
// By value: six words fill the INTEGER registers, so the records go to the
// stack at multiples of 32 and 64. Returns their sum, or 0 if either copy is
// off its alignment; the result is MEMORY.
struct w64 w_sum(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f,
                 uint64_t s1, struct w32 x, struct w64 y, uint64_t s2);
struct wpage wpage_next(struct wpage p);
// Adds one to a byte Kova holds.
void bump(uint8_t *b);
