// The runtime's byte search, under `os::find_byte` and `os::find` of one byte (`core.h`), so
// under `String.lines`, `split`, `find` and the line readers. The `memchr` a written static
// program links is a byte at a time (Zig's `libzigc.a`, which comes before musl's); this one
// compares 16 bytes at a time with SSE2, which every x86-64 has, and is the one search in
// every build, glibc's included. Self-contained: `find_byte_test.c` compiles it alone.
//
// Every load is an aligned 16-byte block that holds at least one byte of the range, so none
// crosses into a page the range doesn't touch: the bytes before the start and past the end
// it reads lie in the first and the last byte's own blocks, and their matches are masked off.
// Those reads are outside the object, which AddressSanitizer reports and ThreadSanitizer may
// take for a race, so a sanitized build, or a target with no SSE2, calls the C library's
// `memchr`, which the sanitizers check by the range alone.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if !defined(__SSE2__) || defined(__SANITIZE_ADDRESS__) || defined(__SANITIZE_THREAD__)
#define KOVA_FIND_BYTE_LIBC 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer) || \
    __has_feature(memory_sanitizer) || __has_feature(hwaddress_sanitizer)
#define KOVA_FIND_BYTE_LIBC 1
#endif
#endif

#ifndef KOVA_FIND_BYTE_LIBC
#include <emmintrin.h>
#endif

// The index of the first `b` in the `count` bytes at `items`, or `count` when there is none.
// `items` may be NULL when `count` is 0.
static inline __attribute__((unused)) size_t kova_find_byte(const uint8_t *items, size_t count, uint8_t b) {
    if (count == 0) return 0;
#ifdef KOVA_FIND_BYTE_LIBC
    const uint8_t *p = memchr(items, b, count);
    return p == NULL ? count : (size_t)(p - items);
#else
    const __m128i want = _mm_set1_epi8((char)b);
    const size_t skip = (uintptr_t)items & 15;
    const __m128i *at = (const __m128i *)((uintptr_t)items - skip);
    // The first block: its bytes before `items` shifted out, those past the end masked.
    unsigned mask = (unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(_mm_load_si128(at), want)) >> skip;
    size_t done = 16 - skip;
    if (count < done) mask &= (1u << count) - 1;
    if (mask != 0) return (size_t)__builtin_ctz(mask);
    if (count <= done) return count;
    at++;
    // Four whole blocks at a time, one test for all 64 bytes.
    for (; count - done >= 64; done += 64, at += 4) {
        const __m128i m0 = _mm_cmpeq_epi8(_mm_load_si128(at), want);
        const __m128i m1 = _mm_cmpeq_epi8(_mm_load_si128(at + 1), want);
        const __m128i m2 = _mm_cmpeq_epi8(_mm_load_si128(at + 2), want);
        const __m128i m3 = _mm_cmpeq_epi8(_mm_load_si128(at + 3), want);
        if (_mm_movemask_epi8(_mm_or_si128(_mm_or_si128(m0, m1), _mm_or_si128(m2, m3))) != 0) {
            const uint64_t all = (uint64_t)(unsigned)_mm_movemask_epi8(m0) |
                                 (uint64_t)(unsigned)_mm_movemask_epi8(m1) << 16 |
                                 (uint64_t)(unsigned)_mm_movemask_epi8(m2) << 32 |
                                 (uint64_t)(unsigned)_mm_movemask_epi8(m3) << 48;
            return done + (size_t)__builtin_ctzll(all);
        }
    }
    // The rest, a block at a time; the last masked to the bytes in range.
    for (; done < count; done += 16, at++) {
        mask = (unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(_mm_load_si128(at), want));
        if (count - done < 16) mask &= (1u << (count - done)) - 1;
        if (mask != 0) return done + (size_t)__builtin_ctz(mask);
    }
    return count;
#endif
}
