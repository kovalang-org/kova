// The runtime's byte search, under `os::find_byte` and `os::find` of one byte (`core.h`), and
// the compare of 16 bytes with three under `os::regex_skip` and `os::regex_skip_back`, as
// x86-64's (`arch/x86_64/find_byte.h`), with NEON, which every arm64 has, 16 bytes at a time:
// the `memchr` a written static program links is a byte at a time (Zig's `libzigc.a`, which
// comes before musl's). Also the 16 starts at a time of the substring search
// (`kova_find_pair`, under `core/find.h`). Self-contained: `core/find_test.c` compiles it
// alone.
//
// Written with the C compiler's vector types, not `<arm_neon.h>`, whose builtins are each
// Clang's own release's. NEON has no instruction that gathers a compare's lanes into one bit
// each: narrowing each 16-bit pair of lanes by 4 bits (`shrn`) gives 4 bits a byte in 64, and a
// byte's index is the first set bit's over 4.
//
// As on x86-64, every load of the byte search is an aligned 16-byte block that holds at least
// one byte of the range, so none crosses into a page the range doesn't touch, and its matches
// outside the range are masked off; a sanitized build, which would report those reads, calls
// the C library's `memchr`.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
#define KOVA_FIND_BYTE_LIBC 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer) || \
    __has_feature(memory_sanitizer) || __has_feature(hwaddress_sanitizer)
#define KOVA_FIND_BYTE_LIBC 1
#endif
#endif

typedef uint8_t kova_u8x16 __attribute__((vector_size(16)));
typedef uint16_t kova_u16x8 __attribute__((vector_size(16)));
typedef uint8_t kova_u8x8 __attribute__((vector_size(8)));

// The 16 bytes at `p`, aligned or not.
static inline __attribute__((unused)) kova_u8x16 kova_find_load(const uint8_t *p) {
    kova_u8x16 v;
    memcpy(&v, p, 16);
    return v;
}

// Each of the 16 bytes at `p` compared with `b`: all ones where equal, else 0.
static inline __attribute__((unused)) kova_u8x16 kova_find_eq(const uint8_t *p, uint8_t b) {
    return (kova_u8x16)(kova_find_load(p) == (kova_u8x16){0} + b);
}

// 4 bits for each of a compare's 16 lanes, all set where the lane is.
static inline __attribute__((unused)) uint64_t kova_find_lanes(kova_u8x16 eq) {
    const kova_u8x8 narrow = __builtin_convertvector((kova_u16x8)eq >> 4, kova_u8x8);
    uint64_t lanes;
    memcpy(&lanes, &narrow, 8);
    return lanes;
}

// The index of the first `b` in the `count` bytes at `items`, or `count` when there is none.
// `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b) {
    if (count == 0) return 0;
#ifdef KOVA_FIND_BYTE_LIBC
    const uint8_t *p = memchr(items, b, count);
    return p == NULL ? count : (size_t)(p - items);
#else
    const size_t skip = (uintptr_t)items & 15;
    const uint8_t *at = items - skip;
    // The first block: its bytes before `items` shifted out, those past the end masked.
    uint64_t mask = kova_find_lanes(kova_find_eq(at, b)) >> (skip * 4);
    size_t done = 16 - skip;
    if (count < done) mask &= ((uint64_t)1 << (count * 4)) - 1;
    if (mask != 0) return (size_t)__builtin_ctzll(mask) >> 2;
    if (count <= done) return count;
    at += 16;
    // Four whole blocks at a time, one test for all 64 bytes.
    for (; count - done >= 64; done += 64, at += 64) {
        const kova_u8x16 m0 = kova_find_eq(at, b), m1 = kova_find_eq(at + 16, b);
        const kova_u8x16 m2 = kova_find_eq(at + 32, b), m3 = kova_find_eq(at + 48, b);
        if (kova_find_lanes(m0 | m1 | m2 | m3) != 0) {
            if ((mask = kova_find_lanes(m0)) != 0) return done + ((size_t)__builtin_ctzll(mask) >> 2);
            if ((mask = kova_find_lanes(m1)) != 0) return done + 16 + ((size_t)__builtin_ctzll(mask) >> 2);
            if ((mask = kova_find_lanes(m2)) != 0) return done + 32 + ((size_t)__builtin_ctzll(mask) >> 2);
            return done + 48 + ((size_t)__builtin_ctzll(kova_find_lanes(m3)) >> 2);
        }
    }
    // The rest, a block at a time; the last masked to the bytes in range.
    for (; done < count; done += 16, at += 16) {
        mask = kova_find_lanes(kova_find_eq(at, b));
        if (count - done < 16) mask &= ((uint64_t)1 << ((count - done) * 4)) - 1;
        if (mask != 0) return done + ((size_t)__builtin_ctzll(mask) >> 2);
    }
    return count;
#endif
}

#ifndef KOVA_FIND_BYTE_LIBC
// For the search of any of three bytes (`kova_find_any`, `kova_find_last_any`, under
// `core/find.h`): the bytes, each in every lane; the compare of an aligned block with them,
// all ones in a lane that is one of them; and its mask, `KOVA_FIND_LANE_BITS` a byte.
#define KOVA_FIND_LANE_BITS 4
typedef struct {
    kova_u8x16 b0, b1, b2;
} kova_find_set;
static inline __attribute__((unused)) kova_find_set kova_find_set_of(uint8_t b0, uint8_t b1, uint8_t b2) {
    return (kova_find_set){(kova_u8x16){0} + b0, (kova_u8x16){0} + b1, (kova_u8x16){0} + b2};
}
typedef kova_u8x16 kova_find_eqs;
// The compare of the block at `at` with the first `n` bytes, `n` a constant where inlined.
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq(const uint8_t *at, kova_find_set w, int n) {
    const kova_u8x16 x = kova_find_load(at);
    kova_u8x16 eq = (kova_u8x16)(x == w.b0);
    if (n > 1) eq |= (kova_u8x16)(x == w.b1);
    if (n > 2) eq |= (kova_u8x16)(x == w.b2);
    return eq;
}
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_eqs_or(kova_find_eqs a, kova_find_eqs b) {
    return a | b;
}
static inline __attribute__((unused, always_inline)) uint64_t kova_find_eqs_mask(kova_find_eqs eq) {
    return kova_find_lanes(eq);
}
#endif

// For the substring search (`core/find.h`): bit `j << KOVA_FIND_PAIR_SHIFT` of the result is
// set when `at[o1 + j]` is `b1` and `at[o2 + j]` is `b2`, for each `j` in 0..16; the other
// bits are clear (of each lane's 4, its top one alone is kept). Loads of the 16 bytes from
// `at + o1` and from `at + o2`, which the caller has: none reads outside them, so a sanitized
// build uses it too.
#define KOVA_FIND_PAIR_SHIFT 2
static inline __attribute__((unused)) uint64_t kova_find_pair(const uint8_t *at, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    return kova_find_lanes(kova_find_eq(at + o1, b1) & kova_find_eq(at + o2, b2)) & 0x8888888888888888u;
}

// In each update of the substring search's choice of `o1` and `o2` (`core/find.h`): an empty
// `asm volatile` statement, which a compiler may not execute on a path that doesn't reach it,
// so the update stays a branch, never a select. Clang and GCC for generic arm64 make it a `csel`
// despite the unlikely hint, each byte then waiting for the loads of the one before (72 ns a
// call against 22.5 to 30 on an M4 Pro's Linux VM); Clang for Apple's processors branches on
// the hint, and its code is the same with or without the statement.
#define KOVA_FIND_KEEP_BRANCH() __asm__ volatile("")

// For the substring search (`core/find.h`): from `i`, in steps of 64, the first `i` where one
// of the 64 starts from `i` has `b1` at `o1` and `b2` at `o2`, or the first past `end - 48`
// where none does: four blocks of 16 starts, one test for all 64. Reads the bytes at `o1` and
// `o2` of each start it passes, which the caller has.
static __attribute__((noinline, unused)) size_t kova_find_scan(const uint8_t *items, size_t i, size_t end, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    const uint8_t *p = items + o1, *q = items + o2;
    for (; i + 48 <= end; i += 64) {
        const kova_u8x16 m = (kova_find_eq(p + i, b1) & kova_find_eq(q + i, b2)) |
                             (kova_find_eq(p + i + 16, b1) & kova_find_eq(q + i + 16, b2)) |
                             (kova_find_eq(p + i + 32, b1) & kova_find_eq(q + i + 32, b2)) |
                             (kova_find_eq(p + i + 48, b1) & kova_find_eq(q + i + 48, b2));
        if (kova_find_lanes(m) != 0) break;
    }
    return i;
}
