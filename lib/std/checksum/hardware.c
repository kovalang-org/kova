// `std`'s C is compiled for the baseline CPU of its architecture, which lacks the special CRC
// instructions on x86-64 and Linux's ARMv8. Each CRC function therefore asks, once a
// process, what this CPU has, and only a function compiled for the instruction (`target`) runs it.
//
// CRC-32C runs three streams of the `crc32` instruction at once, each over a third of a block:
// the instruction takes three cycles but starts one a cycle, so one stream waits on its own
// result. The three registers are joined at the end of a block by shifting the first over the
// second's bytes, as if they were zeros, then the second's over the third's, and adding (XOR):
// a CRC is linear, so the register after `a ‖ b` is the register after `a`, shifted over `len(b)`
// zero bytes, XOR the register after `b` from zero. A shift by a fixed length is a table lookup
// per byte of the register, the tables made once (Mark Adler's crc32c.c, which Zig's std follows).
// ARMv8's CRC-32 is the same with the other polynomial. x86-64 has no instruction for CRC-32;
// there PCLMULQDQ folds 64 bytes a step, then 16, and reduces by Barrett's method (Intel, "Fast CRC
// Computation for Generic Polynomials Using PCLMULQDQ Instruction", 2009, as Chromium's zlib).
//
// The three streams, their blocks and `shift` follow Mark Adler's crc32c.c closely (LICENSE-ADLER),
// and `ieee_fold` Chromium's crc32_simd.c (LICENSE-CHROMIUM).
//
// `-DKOVA_CHECKSUM_PORTABLE` tests the CRC tables and the scalar Adler-32 loop.
#include "c.h"
#include "once.h"

#include <stdbool.h>
#include <string.h>

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && (defined(__x86_64__) || defined(__aarch64__))
#define HARDWARE 1
#else
#define HARDWARE 0
#endif

#if HARDWARE && defined(__x86_64__)
#include <cpuid.h>
#include <nmmintrin.h>
#include <wmmintrin.h>
#define CRC_TARGET __attribute__((target("sse4.2,crc32")))
#elif HARDWARE && defined(__aarch64__)
#include <arm_acle.h>
#if defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_CRC32
#define HWCAP_CRC32 (1 << 7)
#endif
#endif
#if defined(__clang__)
#define CRC_TARGET __attribute__((target("crc")))
#else
#define CRC_TARGET __attribute__((target("+crc")))
#endif
#endif

#if HARDWARE

// The reflected polynomials, as the instructions take them.
#define CASTAGNOLI 0x82f63b78u
#define IEEE 0xedb88320u

// The two lengths of a stream in a block: long ones join the registers less often, short ones
// take inputs from 768 bytes. Each a power of two, as `make_shift` needs.
#define LONG 8192
#define SHORT 256

// What shifting a register over a fixed number of zero bytes gives, by each of its four bytes.
typedef uint32_t shift_table[4][256];

// A register is a polynomial modulo the reflected polynomial `poly`: bit 31 holds the coefficient
// of x^0, bit 0 that of x^31. Shifting it over one zero bit multiplies it by x.
static uint32_t times_x(uint32_t a, uint32_t poly) {
    return a & 1 ? (a >> 1) ^ poly : a >> 1;
}

static uint32_t times(uint32_t a, uint32_t b, uint32_t poly) {
    uint32_t product = 0;
    for (; a != 0; a <<= 1, b = times_x(b, poly))
        if (a >> 31) product ^= b;
    return product;
}

// `t` for shifting a register of the reflected polynomial `poly` over `n` zero bytes, `n` a
// power of two: multiplying it by x^(8n), which is x squared until it is that (as zlib's
// crc32_combine). Bit `i` of the register holds x^(31 - i), so its entry is x^(8n) times that:
// the entry of the bit above it, times x. The shift is linear: a byte's entry is the XOR of its
// bits' entries, a few hundred XORs where a matrix product a byte cost a hundred times as much.
static void make_shift(shift_table t, uint32_t poly, size_t n) {
    uint32_t power = (uint32_t)1 << 30; // x
    for (size_t bits = 1; bits < 8 * n; bits *= 2) power = times(power, power, poly);
    for (int i = 31; i >= 0; i--, power = times_x(power, poly)) t[i / 8][1u << (i % 8)] = power;
    for (int k = 0; k < 4; k++)
        for (unsigned high = 2; high < 256; high *= 2)
            for (unsigned low = 1; low < high; low++) t[k][high | low] = t[k][high] ^ t[k][low];
}

static uint32_t shift(const shift_table t, uint32_t crc) {
    return t[0][crc & 0xff] ^ t[1][(crc >> 8) & 0xff] ^ t[2][(crc >> 16) & 0xff] ^ t[3][crc >> 24];
}

static uint64_t load64(const uint8_t *p) {
    uint64_t w;
    memcpy(&w, p, 8);
    return w;
}

static pthread_once_t once = PTHREAD_ONCE_INIT;
// Set, with release, as `init` ends: a call that sees it skips `pthread_once`'s call, which costs
// a short input as much as its CRC.
static bool ready;
static bool has_crc32c, has_crc32;
static shift_table castagnoli_long, castagnoli_short;
#if defined(__aarch64__)
static shift_table ieee_long, ieee_short;
#endif

static void init(void) {
#if defined(__x86_64__)
    unsigned a, b, c, d;
    if (__get_cpuid(1, &a, &b, &c, &d)) {
        has_crc32c = (c & bit_SSE4_2) != 0;
        has_crc32 = (c & bit_PCLMUL) != 0;
    }
#elif defined(__APPLE__)
    // Every Apple-silicon Mac has ARMv8's CRC32, and every device iOS 17 runs on.
    has_crc32c = has_crc32 = true;
#elif defined(__linux__)
    has_crc32c = has_crc32 = (getauxval(AT_HWCAP) & HWCAP_CRC32) != 0;
#endif
#ifdef KOVA_CHECKSUM_PORTABLE
    has_crc32c = has_crc32 = false;
#endif
    if (has_crc32c) {
        make_shift(castagnoli_long, CASTAGNOLI, LONG);
        make_shift(castagnoli_short, CASTAGNOLI, SHORT);
    }
#if defined(__aarch64__)
    if (has_crc32) {
        make_shift(ieee_long, IEEE, LONG);
        make_shift(ieee_short, IEEE, SHORT);
    }
#endif
    __atomic_store_n(&ready, true, __ATOMIC_RELEASE);
}

static void found(void) {
    if (!__atomic_load_n(&ready, __ATOMIC_ACQUIRE)) pthread_once(&once, init);
}

// One step of the instruction: eight bytes, or one.
#if defined(__x86_64__)
// crc32q clears the upper half itself. Narrowing and widening between words adds moves.
typedef uint64_t crc_word;
CRC_TARGET static inline crc_word step64(crc_word crc, uint64_t w, bool castagnoli) {
    (void)castagnoli;
    return _mm_crc32_u64(crc, w);
}
CRC_TARGET static inline uint32_t step8(uint32_t crc, uint8_t b, bool castagnoli) {
    (void)castagnoli;
    return _mm_crc32_u8(crc, b);
}
#else
typedef uint32_t crc_word;
CRC_TARGET static inline crc_word step64(crc_word crc, uint64_t w, bool castagnoli) {
    return castagnoli ? __crc32cd(crc, w) : __crc32d(crc, w);
}
CRC_TARGET static inline uint32_t step8(uint32_t crc, uint8_t b, bool castagnoli) {
    return castagnoli ? __crc32cb(crc, b) : __crc32b(crc, b);
}
#endif

// Blocks of three streams of `len` bytes, while `*n` holds one.
CRC_TARGET static inline __attribute__((always_inline)) uint32_t blocks(crc_word crc0, const uint8_t **p, size_t *n, size_t len, const shift_table t, bool castagnoli) {
    while (*n >= 3 * len) {
        const uint8_t *q = *p, *end = *p + len;
        crc_word crc1 = 0, crc2 = 0;
#pragma GCC unroll 8
        do {
            crc0 = step64(crc0, load64(q), castagnoli);
            crc1 = step64(crc1, load64(q + len), castagnoli);
            crc2 = step64(crc2, load64(q + 2 * len), castagnoli);
            q += 8;
        } while (q < end);
        crc0 = shift(t, (uint32_t)crc0) ^ crc1;
        crc0 = shift(t, (uint32_t)crc0) ^ crc2;
        *p += 3 * len;
        *n -= 3 * len;
    }
    return (uint32_t)crc0;
}

// The register after the `n` bytes at `p`, all of them by the instruction.
CRC_TARGET static inline __attribute__((always_inline)) uint32_t streams(uint32_t crc, const uint8_t *p, size_t n, const shift_table long_t, const shift_table short_t, bool castagnoli) {
    for (; n > 0 && ((uintptr_t)p & 7) != 0; p++, n--) crc = step8(crc, *p, castagnoli);
    crc = blocks(crc, &p, &n, LONG, long_t, castagnoli);
    crc = blocks(crc, &p, &n, SHORT, short_t, castagnoli);
    for (; n >= 8; p += 8, n -= 8) crc = (uint32_t)step64(crc, load64(p), castagnoli);
    for (; n > 0; p++, n--) crc = step8(crc, *p, castagnoli);
    return crc;
}

CRC_TARGET static uint32_t castagnoli_streams(uint32_t crc, const uint8_t *p, size_t n) {
    return streams(crc, p, n, castagnoli_long, castagnoli_short, true);
}

#if defined(__aarch64__)
CRC_TARGET static uint32_t ieee_streams(uint32_t crc, const uint8_t *p, size_t n) {
    return streams(crc, p, n, ieee_long, ieee_short, false);
}
#else
// The register after the `n` bytes at `p`, `n` a multiple of 16 and at least 16: from 64 bytes,
// four 16-byte lanes are each multiplied (carry-less) by x to the power of 512 bits, modulo the
// polynomial, and the next 64 bytes added, then folded into one lane; the lane takes the 16-byte
// blocks left the same way, by x to the power of 128, and is reduced to 32 bits. The constants are
// Intel's for the reflected IEEE polynomial: k1, k2 fold 64 bytes, k3, k4 16, k5 64 bits to 32,
// then the polynomial and Barrett's μ.
__attribute__((target("pclmul,sse2"))) static uint32_t ieee_fold(uint32_t crc, const uint8_t *p, size_t n) {
    const __m128i k1k2 = _mm_set_epi64x(0x01c6e41596, 0x0154442bd4);
    const __m128i k3k4 = _mm_set_epi64x(0x00ccaa009e, 0x01751997d0);
    const __m128i k5k0 = _mm_set_epi64x(0, 0x0163cd6124);
    const __m128i poly = _mm_set_epi64x(0x01f7011641, 0x01db710641);
    const __m128i low32 = _mm_setr_epi32(~0, 0, ~0, 0);

    __m128i x1 = _mm_xor_si128(_mm_loadu_si128((const __m128i *)p), _mm_cvtsi32_si128((int)crc));
    __m128i y;
    if (n < 64) {
        p += 16;
        n -= 16;
    } else {
        __m128i x2 = _mm_loadu_si128((const __m128i *)(p + 0x10));
        __m128i x3 = _mm_loadu_si128((const __m128i *)(p + 0x20));
        __m128i x4 = _mm_loadu_si128((const __m128i *)(p + 0x30));
        p += 64;
        n -= 64;
        for (; n >= 64; p += 64, n -= 64) {
            __m128i y1 = _mm_clmulepi64_si128(x1, k1k2, 0x00), y2 = _mm_clmulepi64_si128(x2, k1k2, 0x00);
            __m128i y3 = _mm_clmulepi64_si128(x3, k1k2, 0x00), y4 = _mm_clmulepi64_si128(x4, k1k2, 0x00);
            x1 = _mm_clmulepi64_si128(x1, k1k2, 0x11);
            x2 = _mm_clmulepi64_si128(x2, k1k2, 0x11);
            x3 = _mm_clmulepi64_si128(x3, k1k2, 0x11);
            x4 = _mm_clmulepi64_si128(x4, k1k2, 0x11);
            x1 = _mm_xor_si128(_mm_xor_si128(x1, y1), _mm_loadu_si128((const __m128i *)(p + 0x00)));
            x2 = _mm_xor_si128(_mm_xor_si128(x2, y2), _mm_loadu_si128((const __m128i *)(p + 0x10)));
            x3 = _mm_xor_si128(_mm_xor_si128(x3, y3), _mm_loadu_si128((const __m128i *)(p + 0x20)));
            x4 = _mm_xor_si128(_mm_xor_si128(x4, y4), _mm_loadu_si128((const __m128i *)(p + 0x30)));
        }
        // Four lanes into one.
        y = _mm_clmulepi64_si128(x1, k3k4, 0x00);
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), x2), y);
        y = _mm_clmulepi64_si128(x1, k3k4, 0x00);
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), x3), y);
        y = _mm_clmulepi64_si128(x1, k3k4, 0x00);
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), x4), y);
    }
    for (; n >= 16; p += 16, n -= 16) {
        y = _mm_clmulepi64_si128(x1, k3k4, 0x00);
        x1 = _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x1, k3k4, 0x11), _mm_loadu_si128((const __m128i *)p)), y);
    }
    // 128 bits to 64, then to 32.
    y = _mm_clmulepi64_si128(x1, k3k4, 0x10);
    x1 = _mm_xor_si128(_mm_srli_si128(x1, 8), y);
    y = _mm_srli_si128(x1, 4);
    x1 = _mm_xor_si128(_mm_clmulepi64_si128(_mm_and_si128(x1, low32), k5k0, 0x00), y);
    // Barrett's reduction.
    y = _mm_clmulepi64_si128(_mm_and_si128(x1, low32), poly, 0x10);
    y = _mm_clmulepi64_si128(_mm_and_si128(y, low32), poly, 0x00);
    x1 = _mm_xor_si128(x1, y);
    return (uint32_t)_mm_cvtsi128_si32(_mm_srli_si128(x1, 4));
}
#endif

#endif // HARDWARE

size_t kova_checksum_crc32c(uint32_t *crc, const uint8_t *p, size_t n) {
#if HARDWARE
    found();
    if (has_crc32c) {
        *crc = castagnoli_streams(*crc, p, n);
        return n;
    }
#else
    (void)crc, (void)p;
#endif
    (void)n;
    return 0;
}

size_t kova_checksum_crc32(uint32_t *crc, const uint8_t *p, size_t n) {
#if HARDWARE
#if defined(__aarch64__)
    found();
    if (has_crc32) {
        *crc = ieee_streams(*crc, p, n);
        return n;
    }
#else
    if (n < 16) return 0;
    found();
    if (has_crc32) {
        size_t whole = n & ~(size_t)15;
        *crc = ieee_fold(*crc, p, whole);
        return whole;
    }
#endif
#else
    (void)crc, (void)p, (void)n;
#endif
    return 0;
}

// The baseline has 128-bit vectors on x86-64, arm64 and browser wasm.
#if (HARDWARE || defined(__wasm_simd128__)) && !defined(KOVA_CHECKSUM_PORTABLE)
#define ADLER_VECTORS 1

// Sum adjacent columns in wider lanes. The order within a pair doesn't matter.
typedef uint16_t columns __attribute__((vector_size(16)));
typedef uint32_t pairs __attribute__((vector_size(16)));

static inline pairs pair_sums(columns x) {
    return ((pairs)x & 65535) + ((pairs)x >> 16);
}

static inline uint32_t total(pairs x) {
    return x[0] + x[1] + x[2] + x[3];
}
#else
#define ADLER_VECTORS 0
#endif

// The low half sums the bytes from 1. The high half sums each successive low half.
// At 64 KiB even 255 in every byte keeps low below 2^24 and high below 2^40.
uint32_t kova_checksum_adler32(uint32_t state, const uint8_t *p, size_t n) {
    uint32_t low = state & 65535;
    uint64_t high = state >> 16;
#if ADLER_VECTORS
    // On SSE2, summing the lanes costs more than the scalar loop for the first two rows.
#if defined(__x86_64__)
    const size_t minimum = 48;
#else
    const size_t minimum = 16;
#endif
    while (n >= minimum) {
        size_t block = n >= 256 ? 256 : n & ~(size_t)15;
        columns even = {0}, odd = {0}, prior = {0};
        for (size_t i = 0; i < block; i += 16) {
            columns row;
            memcpy(&row, p + i, 16);
            prior += even + odd;
            even += row & 255;
            odd += row >> 8;
        }
        // Each byte counts once per place left in its row, and 16 times per later row.
        // With 16 rows, prior <= 2*255*(1+...+15) and each product <= 16*255*16.
        columns a = even * (columns){16, 14, 12, 10, 8, 6, 4, 2};
        columns b = odd * (columns){15, 13, 11, 9, 7, 5, 3, 1};
        high += low * block + total(16 * pair_sums(prior) + pair_sums(a) + pair_sums(b));
        low += total(pair_sums(even + odd));
        p += block;
        n -= block;
    }
#endif
    while (n--) {
        low += *p++;
        high += low;
    }
    return (uint32_t)((high % 65521) << 16 | (low % 65521));
}
