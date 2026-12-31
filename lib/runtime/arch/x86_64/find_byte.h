// The x86-64 parts of the runtime's byte search (`kova_find_byte`, `kova_find_any` and
// `kova_find_last_any` in `core/find.h`), under `os::find_byte` and `os::find` of one byte
// (`core.h`), so under `String.lines`, `split`, `find` and the line readers, and under
// `os::regex_skip` and `os::regex_skip_back`. The `memchr` a written static program links is a
// byte at a time (Zig's `libzigc.a`, which comes before musl's); this one compares 16 bytes at
// a time with SSE2, which every x86-64 has, and past a search's first KB 32 with AVX2 where
// the processor has it (`kova_find_wide`, asked once a program), and is the one search in
// every build, glibc's included. Also the 16 starts at a time of the substring search
// (`kova_find_pair`, under `core/find.h`). Self-contained: `core/find_test.c` compiles it with
// `core/find.h` alone.
//
// Every load of the byte search holds at least one byte of the range, and is an aligned block of
// 16 bytes (32 with AVX2) or 16 bytes in one page, so none crosses into a page the range doesn't
// touch: the bytes before the start and past the end it reads lie in the first and the last
// byte's own pages, and their matches are masked off. Those reads are outside the object, which
// AddressSanitizer reports and ThreadSanitizer may take for a race, so a sanitized build, or a
// target with no SSE2, calls the C library's `memchr`, which the sanitizers check by the range
// alone. Valgrind lets an aligned load pass a block's end, but reports the unaligned one where
// text ends a block of C's own `malloc`; it doesn't see the blocks of Kova's heap.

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

#ifndef KOVA_FIND_BYTE_LIBC
// For the search of one to three bytes (`kova_find_byte`, `kova_find_any`, `kova_find_last_any`,
// under `core/find.h`), and of two bytes and the control bytes (`kova_find_control`): the bytes, each
// in every lane; the compare of an aligned block with them, all ones in a lane that is one of them;
// and its mask, `KOVA_FIND_LANE_BITS` a byte.
#define KOVA_FIND_LANE_BITS 1
typedef struct {
    __m128i b0, b1, b2;
} kova_find_set;
static inline __attribute__((unused)) kova_find_set kova_find_set_of(uint8_t b0, uint8_t b1, uint8_t b2) {
    return (kova_find_set){_mm_set1_epi8((char)b0), _mm_set1_epi8((char)b1), _mm_set1_epi8((char)b2)};
}
typedef __m128i kova_find_eqs;
// The compare of the 16 bytes `x` with the first `n` bytes, `n` a constant where inlined; of 4,
// with the first two and every byte below 0x20.
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_block_eq(__m128i x, kova_find_set w, int n) {
    __m128i eq = _mm_cmpeq_epi8(x, w.b0);
    if (n > 1) eq = _mm_or_si128(eq, _mm_cmpeq_epi8(x, w.b1));
    if (n == 3) eq = _mm_or_si128(eq, _mm_cmpeq_epi8(x, w.b2));
    if (n == 4) eq = _mm_or_si128(eq, _mm_cmpeq_epi8(_mm_min_epu8(x, _mm_set1_epi8(0x1f)), x));
    return eq;
}
// The same of the aligned block at `at`, and of the 16 bytes at `at`, aligned or not.
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq(const uint8_t *at, kova_find_set w, int n) {
    return kova_find_block_eq(_mm_load_si128((const __m128i *)at), w, n);
}
static inline __attribute__((unused, always_inline)) kova_find_eqs kova_find_set_eq_any(const uint8_t *at, kova_find_set w, int n) {
    return kova_find_block_eq(_mm_loadu_si128((const __m128i_u *)at), w, n);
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
    const __m128i x = _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i_u *)(at + o1)), _mm_set1_epi8((char)b1));
    const __m128i y = _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i_u *)(at + o2)), _mm_set1_epi8((char)b2));
    return (unsigned)_mm_movemask_epi8(_mm_and_si128(x, y));
}

// The 16 starts from `at` that have `w1`'s byte at `p` and `w2`'s at `q` (offsets from `at`):
// all ones in the lane of each.
static inline __attribute__((unused)) __m128i kova_find_pair16(const uint8_t *p, const uint8_t *q, __m128i w1, __m128i w2) {
    return _mm_and_si128(_mm_cmpeq_epi8(_mm_loadu_si128((const __m128i_u *)p), w1),
                         _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i_u *)q), w2));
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
// The asking, out of line: CPUID writes `rbx`, which the searches that ask would otherwise save
// and restore on every call.
static __attribute__((noinline, cold, unused)) int kova_find_cpu_ask(void) {
    unsigned r[4], lo, hi;
    int state = KOVA_CPU_KNOWN;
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
    return state;
}
static inline __attribute__((unused)) int kova_find_cpu(void) {
    const int state = __atomic_load_n(&kova_find_cpu_state, __ATOMIC_RELAXED);
    return state != 0 ? state : kova_find_cpu_ask();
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

#ifndef KOVA_FIND_BYTE_LIBC
// The search of one to three bytes with AVX2, for the rest of a range past its first
// `KOVA_FIND_WIDE_FROM` bytes where `kova_find_wide` says the processor has it (`core/find.h`):
// `kova_find_any_n` and `kova_find_last_any_n` with aligned blocks of 32 bytes, four a test,
// half the instructions a byte of SSE2's (twice the bytes a nanosecond on a Zen 4 over 4 KB).
// Compiled for AVX2 whatever the target, as `kova_find_scan_avx2`.
//
// Not from the start: a search that stops within a few hundred bytes, as one for a line's end
// mostly does, pays more for the call than the wider blocks save, and on a text streamed from
// memory (regex_logs' lines of about 220 bytes) a switch to them part way through each search
// made the whole program 4% slower; past a KB a search is long enough for them. A test sets the
// bound lower to reach them in shorter ranges.
#define KOVA_FIND_WIDE 1
#ifndef KOVA_FIND_WIDE_FROM
#define KOVA_FIND_WIDE_FROM 1024
#endif
static inline __attribute__((unused)) int kova_find_wide(void) {
    return kova_find_avx2();
}
// The same without asking: 1 or 0, or -1 before the processor is asked. A search with a path
// that may call to ask saves registers on every path.
static inline __attribute__((unused)) int kova_find_wide_known(void) {
    const int state = __atomic_load_n(&kova_find_cpu_state, __ATOMIC_RELAXED);
    return state == 0 ? -1 : (state & KOVA_CPU_AVX2) != 0;
}

// The compare of the aligned block of 32 bytes at `at` with the first `n` of `w`, all ones in a
// lane that is one of them, `n` a constant where inlined; and its mask, a bit a byte.
static inline __attribute__((unused, always_inline, target("avx2"))) kova_u8x32 kova_find_eq32(const uint8_t *at, const kova_u8x32 w[3], int n) {
    kova_u8x32 x;
    memcpy(&x, at, 32);
    kova_u8x32 eq = (kova_u8x32)(x == w[0]);
    if (n > 1) eq |= (kova_u8x32)(x == w[1]);
    if (n > 2) eq |= (kova_u8x32)(x == w[2]);
    return eq;
}
static inline __attribute__((unused, always_inline, target("avx2"))) uint32_t kova_find_mask32(kova_u8x32 eq) {
    return (uint32_t)__builtin_ia32_pmovmskb256((kova_i8x32)eq);
}

static inline __attribute__((unused, always_inline, target("avx2"))) size_t kova_find_any32(const uint8_t *items, size_t count, const kova_u8x32 w[3], int n) {
    const size_t skip = (uintptr_t)items & 31;
    const uint8_t *at = items - skip;
    // The first block: its bytes before `items` shifted out, those past the end masked.
    uint32_t mask = kova_find_mask32(kova_find_eq32(at, w, n)) >> skip;
    size_t done = 32 - skip;
    if (count < done) mask &= ((uint32_t)1 << count) - 1;
    if (mask != 0) return (size_t)__builtin_ctz(mask);
    if (count <= done) return count;
    at += 32;
    // Four whole blocks at a time, one test for all 128 bytes.
    for (; count - done >= 128; done += 128, at += 128) {
        const kova_u8x32 e0 = kova_find_eq32(at, w, n), e1 = kova_find_eq32(at + 32, w, n);
        const kova_u8x32 e2 = kova_find_eq32(at + 64, w, n), e3 = kova_find_eq32(at + 96, w, n);
        if (kova_find_mask32(e0 | e1 | e2 | e3) != 0) {
            const uint64_t lo = kova_find_mask32(e0) | (uint64_t)kova_find_mask32(e1) << 32;
            if (lo != 0) return done + (size_t)__builtin_ctzll(lo);
            return done + 64 + (size_t)__builtin_ctzll(kova_find_mask32(e2) | (uint64_t)kova_find_mask32(e3) << 32);
        }
    }
    // The rest, a block at a time; the last masked to the bytes in range.
    for (; done < count; done += 32, at += 32) {
        mask = kova_find_mask32(kova_find_eq32(at, w, n));
        if (count - done < 32) mask &= ((uint32_t)1 << (count - done)) - 1;
        if (mask != 0) return done + (size_t)__builtin_ctz(mask);
    }
    return count;
}

static inline __attribute__((unused, always_inline, target("avx2"))) size_t kova_find_last_any32(const uint8_t *items, size_t count, const kova_u8x32 w[3], int n) {
    // The block of the last byte: its bytes past the end masked, and those before `items`.
    const uint8_t *at = (const uint8_t *)(((uintptr_t)(items + count - 1)) & ~(uintptr_t)31);
    const size_t in = (size_t)(items + count - at);
    uint32_t mask = kova_find_mask32(kova_find_eq32(at, w, n));
    if (in < 32) mask &= ((uint32_t)1 << in) - 1;
    if (at < items) mask &= ~(((uint32_t)1 << (size_t)(items - at)) - 1);
    if (mask != 0) return (size_t)(at - items) + (size_t)(31 - __builtin_clz(mask));
    if (at <= items) return count;
    // The bytes before `at` still to search, four whole blocks at a time while there are, then
    // a block at a time, the first masked to the bytes in range.
    size_t left = (size_t)(at - items);
    for (; left >= 128; left -= 128) {
        at -= 128;
        const kova_u8x32 e0 = kova_find_eq32(at, w, n), e1 = kova_find_eq32(at + 32, w, n);
        const kova_u8x32 e2 = kova_find_eq32(at + 64, w, n), e3 = kova_find_eq32(at + 96, w, n);
        if (kova_find_mask32(e0 | e1 | e2 | e3) != 0) {
            const size_t base = (size_t)(at - items);
            const uint64_t hi = kova_find_mask32(e2) | (uint64_t)kova_find_mask32(e3) << 32;
            if (hi != 0) return base + 64 + (size_t)(63 - __builtin_clzll(hi));
            return base + (size_t)(63 - __builtin_clzll(kova_find_mask32(e0) | (uint64_t)kova_find_mask32(e1) << 32));
        }
    }
    while (left > 0) {
        at -= 32;
        mask = kova_find_mask32(kova_find_eq32(at, w, n));
        if (left < 32) {
            mask &= ~(((uint32_t)1 << (32 - left)) - 1);
            left = 0;
        } else {
            left -= 32;
        }
        if (mask != 0) return (size_t)(at - items) + (size_t)(31 - __builtin_clz(mask));
    }
    return count;
}

// The index of the first of the `count` bytes at `items` from `from` on
// (`kova_find_any_wide_run`), or of the last before `end` (`kova_find_last_any_wide_run`),
// that is one of the first `n` bytes of `set`, the low three, which differ; `count` when there
// is none. Ranges of a byte or more.
static __attribute__((noinline, unused, target("avx2"))) size_t kova_find_any_wide_run(const uint8_t *items, size_t count, size_t from, uint32_t set, int n) {
    const kova_u8x32 w[3] = {(kova_u8x32){0} + (uint8_t)set, (kova_u8x32){0} + (uint8_t)(set >> 8), (kova_u8x32){0} + (uint8_t)(set >> 16)};
    if (n == 1) return from + kova_find_any32(items + from, count - from, w, 1);
    if (n == 2) return from + kova_find_any32(items + from, count - from, w, 2);
    return from + kova_find_any32(items + from, count - from, w, 3);
}
static __attribute__((noinline, unused, target("avx2"))) size_t kova_find_last_any_wide_run(const uint8_t *items, size_t count, size_t end, uint32_t set, int n) {
    const kova_u8x32 w[3] = {(kova_u8x32){0} + (uint8_t)set, (kova_u8x32){0} + (uint8_t)(set >> 8), (kova_u8x32){0} + (uint8_t)(set >> 16)};
    const size_t j = n == 1 ? kova_find_last_any32(items, end, w, 1) : n == 2 ? kova_find_last_any32(items, end, w, 2) : kova_find_last_any32(items, end, w, 3);
    return j < end ? j : count;
}
#endif
