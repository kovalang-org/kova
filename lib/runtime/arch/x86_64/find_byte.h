// The runtime's byte search, under `os::find_byte` and `os::find` of one byte (`core.h`), so
// under `String.lines`, `split`, `find` and the line readers, and the compare of 16 bytes with
// three under `os::regex_skip` and `os::regex_skip_back` (`core/find.h`). The `memchr` a
// written static program links is a byte at a time (Zig's `libzigc.a`, which comes before
// musl's); this one compares 16 bytes at a time with SSE2, which every x86-64 has, and is the
// one search in every build, glibc's included. Also the 16 starts at a time of the substring search
// (`kova_find_pair`, under `core/find.h`). Self-contained: `core/find_test.c` compiles it
// alone.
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

#ifdef __SSE2__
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

#ifndef KOVA_FIND_BYTE_LIBC
// For the search of any of three bytes (`kova_find_any`, `kova_find_last_any`, under
// `core/find.h`): the bytes, each in every lane; the compare of an aligned block with them,
// all ones in a lane that is one of them; and its mask, `KOVA_FIND_LANE_BITS` a byte.
#define KOVA_FIND_LANE_BITS 1
typedef struct {
    __m128i b0, b1, b2;
} kova_find_set;
static inline __attribute__((unused)) kova_find_set kova_find_set_of(uint8_t b0, uint8_t b1, uint8_t b2) {
    return (kova_find_set){_mm_set1_epi8((char)b0), _mm_set1_epi8((char)b1), _mm_set1_epi8((char)b2)};
}
typedef __m128i kova_find_eqs;
// The compare of the block at `at` with the first `n` bytes, `n` a constant where inlined.
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq(const uint8_t *at, kova_find_set w, int n) {
    const __m128i x = _mm_load_si128((const __m128i *)at);
    __m128i eq = _mm_cmpeq_epi8(x, w.b0);
    if (n > 1) eq = _mm_or_si128(eq, _mm_cmpeq_epi8(x, w.b1));
    if (n > 2) eq = _mm_or_si128(eq, _mm_cmpeq_epi8(x, w.b2));
    return eq;
}
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_eqs_or(kova_find_eqs a, kova_find_eqs b) {
    return _mm_or_si128(a, b);
}
static inline __attribute__((unused, always_inline)) uint64_t kova_find_eqs_mask(kova_find_eqs eq) {
    return (unsigned)_mm_movemask_epi8(eq);
}
#endif

#ifdef __SSE2__
// For the substring search (`core/find.h`): bit `j << KOVA_FIND_PAIR_SHIFT` of the result is
// set when `at[o1 + j]` is `b1` and `at[o2 + j]` is `b2`, for each `j` in 0..16; the other
// bits are clear. Unaligned loads of the 16 bytes from `at + o1` and from `at + o2`, which the
// caller has: none reads outside them, so a sanitized build uses it too.
#define KOVA_FIND_PAIR_SHIFT 0
static inline __attribute__((unused)) uint64_t kova_find_pair(const uint8_t *at, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    const __m128i x = _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)(at + o1)), _mm_set1_epi8((char)b1));
    const __m128i y = _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)(at + o2)), _mm_set1_epi8((char)b2));
    return (unsigned)_mm_movemask_epi8(_mm_and_si128(x, y));
}

// The 16 starts from `at` that have `w1`'s byte at `p` and `w2`'s at `q` (offsets from `at`):
// all ones in the lane of each.
static inline __attribute__((unused)) __m128i kova_find_pair16(const uint8_t *p, const uint8_t *q, __m128i w1, __m128i w2) {
    return _mm_and_si128(_mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)p), w1),
                         _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)q), w2));
}

// `kova_find_scan` with SSE2: four blocks of 16 starts, one test for all 64.
static __attribute__((noinline, unused)) size_t kova_find_scan_sse2(const uint8_t *items, size_t i, size_t end, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    const __m128i w1 = _mm_set1_epi8((char)b1), w2 = _mm_set1_epi8((char)b2);
    const uint8_t *p = items + o1, *q = items + o2;
    for (; i + 48 <= end; i += 64) {
        const __m128i m0 = kova_find_pair16(p + i, q + i, w1, w2);
        const __m128i m1 = kova_find_pair16(p + i + 16, q + i + 16, w1, w2);
        const __m128i m2 = kova_find_pair16(p + i + 32, q + i + 32, w1, w2);
        const __m128i m3 = kova_find_pair16(p + i + 48, q + i + 48, w1, w2);
        if (_mm_movemask_epi8(_mm_or_si128(_mm_or_si128(m0, m1), _mm_or_si128(m2, m3))) != 0) break;
    }
    return i;
}

// `kova_find_scan` with AVX2, which most x86-64 processors since 2013 have: two blocks of 32
// starts, half the instructions of SSE2's. Compiled for AVX2 whatever the target, run only
// where `kova_find_avx2` finds it. Written with the C compiler's vector types and its
// `pmovmskb` builtin, not `<immintrin.h>`, whose AVX-512 parts are each Clang's own release's.
typedef uint8_t kova_u8x32 __attribute__((vector_size(32)));
typedef char kova_i8x32 __attribute__((vector_size(32)));
static __attribute__((noinline, unused, target("avx2"))) size_t kova_find_scan_avx2(const uint8_t *items, size_t i, size_t end, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    const kova_u8x32 w1 = (kova_u8x32){0} + b1, w2 = (kova_u8x32){0} + b2;
    const uint8_t *p = items + o1, *q = items + o2;
    for (; i + 48 <= end; i += 64) {
        kova_u8x32 x0, y0, x1, y1;
        memcpy(&x0, p + i, 32);
        memcpy(&y0, q + i, 32);
        memcpy(&x1, p + i + 32, 32);
        memcpy(&y1, q + i + 32, 32);
        const kova_i8x32 m = (kova_i8x32)(((x0 == w1) & (y0 == w2)) | ((x1 == w1) & (y1 == w2)));
        if (__builtin_ia32_pmovmskb256(m) != 0) break;
    }
    return i;
}

// What the processor runs beyond SSE2, asked once a program (CPUID, then XGETBV's XMM and YMM
// bits for AVX2, which the OS must save): 0 before, then `KOVA_CPU_KNOWN` with a bit for each
// of SSSE3 and AVX2. A test sets it to run the other scans.
#define KOVA_CPU_KNOWN 1
#define KOVA_CPU_AVX2 2
#define KOVA_CPU_SSSE3 4
static int kova_find_cpu_state __attribute__((unused));
static inline __attribute__((unused)) void kova_find_cpuid(unsigned leaf, unsigned r[4]) {
    __asm__("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(0));
}
static inline __attribute__((unused)) int kova_find_cpu(void) {
    int state = __atomic_load_n(&kova_find_cpu_state, __ATOMIC_RELAXED);
    if (state == 0) {
        unsigned r[4], lo, hi;
        state = KOVA_CPU_KNOWN;
        kova_find_cpuid(0, r);
        if (r[0] >= 1) {
            kova_find_cpuid(1, r);
            if (r[2] >> 9 & 1) state |= KOVA_CPU_SSSE3;
            // OSXSAVE (bit 27) and AVX (28): XGETBV runs, and the processor has the YMM registers.
            const int avx = (r[2] >> 27 & 3) == 3;
            kova_find_cpuid(0, r);
            if (avx && r[0] >= 7) {
                __asm__("xgetbv" : "=a"(lo), "=d"(hi) : "c"(0));
                kova_find_cpuid(7, r);
                if ((lo & 6) == 6 && (r[1] >> 5 & 1)) state |= KOVA_CPU_AVX2;
            }
        }
        __atomic_store_n(&kova_find_cpu_state, state, __ATOMIC_RELAXED);
    }
    return state;
}
static inline __attribute__((unused)) int kova_find_avx2(void) {
    return (kova_find_cpu() & KOVA_CPU_AVX2) != 0;
}

// For the substring search (`core/find.h`): from `i`, in steps of 64, the first `i` where one
// of the 64 starts from `i` has `b1` at `o1` and `b2` at `o2`, or the first past `end - 48`
// where none does. Reads the bytes at `o1` and `o2` of each start it passes, which the caller
// has.
static inline __attribute__((unused)) size_t kova_find_scan(const uint8_t *items, size_t i, size_t end, size_t o1, size_t o2, uint8_t b1, uint8_t b2) {
    if (kova_find_avx2()) return kova_find_scan_avx2(items, i, end, o1, o2, b1, b2);
    return kova_find_scan_sse2(items, i, end, o1, o2, b1, b2);
}
#endif
