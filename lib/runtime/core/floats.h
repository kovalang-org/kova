#include <fenv.h>
#include <limits.h>

// The shortest decimal of a float, by Schubfach (Giulietti, "The Schubfach way to render
// doubles"), as Java's `DoubleToDecimal` does it. The paper's g for 10^e is
// floor(10^e 2^(125 - floor(log2 10^e))) + 1, a 126-bit number. Of the 617 a double uses,
// e from -292 to 324, one in 27 is held, and the others are that times a power of 5, shifted,
// then fixed by 0 to 2 held in `kova_g_fix`, 2 bits each. Its products are `unsigned __int128`,
// which GCC and Clang provide on the targeted 64-bit architectures.
#ifndef __SIZEOF_INT128__
#error "kova's C needs unsigned __int128, for the float formatter: a 64-bit target"
#endif
static const uint64_t kova_g_base[23][2] = {
    {0x3fddec7f2faf3713, 0xc97a3a2704eec3de}, {0x33975cffd00b6638, 0xfec28f484b7204a3},
    {0x29acd2b63277f01b, 0xfd0bea92303a9207}, {0x21aa34e7bddc592f, 0x2b977fe70080cc65},
    {0x366376bb8641a31d, 0x8eeb75893766c255}, {0x2bef48d41913bab3, 0xf97464a7be42263e},
    {0x237d7beaf165e723, 0xf2a34ffe87bd18f0}, {0x39566421e7772aaf, 0x7310829a84074145},
    {0x2e511c24e3ea26f3, 0xbe023903a356cf9a}, {0x256a18dd89e626ab, 0x7779c004de6912aa},
    {0x3c7240202ebdcb2c, 0x54c931a2c4b758ce}, {0x30d4000000000000, 0x0000000000000000},
    {0x27716b6a0adc2d67, 0x7c08000000000000}, {0x3fb942dc0970da82, 0x00bc8db411d4f56d},
    {0x3379bf57826af3c9, 0xbb530089ad579be1}, {0x2994e64c2fdaffd1, 0x6136e0d1ade18547},
    {0x2196e1a496e6f170, 0x82e288e4ae916a6c}, {0x36443dffca01a769, 0x06cae85460253681},
    {0x2bd610599529aeae, 0xce1eb23465c009ec}, {0x23691c6a779cdf89, 0x173abb3fb4a27974},
    {0x39357a08e4a90145, 0x43eaebcffaa94cd2}, {0x2e368598b9ec0285, 0xcf5a9d47cee4d890},
    {0x25549e9480b7c332, 0xc3cde0078310faf2},
};
static const uint64_t kova_pow5[27] = {
    1, 5, 25, 125, 625, 3125, 15625, 78125, 390625, 1953125, 9765625, 48828125, 244140625,
    1220703125, 6103515625, 30517578125, 152587890625, 762939453125, 3814697265625, 19073486328125,
    95367431640625, 476837158203125, 2384185791015625, 11920928955078125, 59604644775390625,
    298023223876953125, 1490116119384765625,
};
static const uint64_t kova_g_fix[20] = {
    0x9500000455144044, 0x5095410555464551, 0x5965155154554505, 0x4555555410595556,
    0x0145451514510515, 0x4150455501001004, 0x5104141014100150, 0x0000001140551500,
    0x0000000100000000, 0x0000000000015500, 0x0000000000000000, 0x0540400000000000,
    0x1000015554444105, 0x5545515004000014, 0x0000000010154554, 0x0044154544500040,
    0x0055655545555041, 0x5555011451010414, 0x0401000959505155, 0x0000000000001550,
};

// floor(a / 2^b) for |a| < 2^52, as C leaves the shift of a negative number to the compiler.
// With it, floor(log2 10^e) here, and floor(log10 2^q) or floor(log10 (3/4 2^q)) for k, as
// the paper computes them.
#define KOVA_FLOOR_SHIFT(a, b) ((int)(((a) + (INT64_C(1) << 52)) >> (b)) - (1 << (52 - (b))))
#define KOVA_FLOG2_POW10(e) KOVA_FLOOR_SHIFT((e) * INT64_C(913124641741), 38)

// The shortest decimal that reads back as `v`, a finite float, as the same value: `s 10^k`,
// `s` with no zero at its end, or 0. `single` is for an `f32`, whose value is read back as an
// `f32`. Returns whether `v` is negative, -0.0 too.
KOVA_FN bool kova_shortest(double v, bool single, uint64_t *digits, int *exp) {
    // `v` is `c 2^q`, `c` of `bits` bits but for a subnormal; an `f32` takes the path of an
    // `f64`, with its own `c`, `q` and bounds.
    uint64_t raw;
    if (single) {
        const float f = (float)v;
        uint32_t r;
        memcpy(&r, &f, sizeof r);
        raw = r;
    } else {
        memcpy(&raw, &v, sizeof raw);
    }
    const int bits = single ? 24 : 53, q_min = single ? -149 : -1074;
    const uint64_t frac = raw & ((UINT64_C(1) << (bits - 1)) - 1);
    const int biased = (int)(raw >> (bits - 1)) & (single ? 0xff : 0x7ff);
    const uint64_t c = biased ? frac | UINT64_C(1) << (bits - 1) : frac;
    const int q = biased ? q_min - 1 + biased : q_min;
    // Then `v` is `s 10^k`. A whole number below 2^bits is itself.
    int k = 0;
    uint64_t s = c;
    if (q < 0 && q > -bits && (c & ((UINT64_C(1) << -q) - 1)) == 0) {
        s = c >> -q;
    } else if (c != 0) {
        // Of the decimals that read back as `v` (the bounds too when `c` is even), one of the
        // fewest digits, then the closest, then the even one. The float below `v` is as far
        // as the one above, but half as far from a power of 2 that starts a binade.
        const bool regular = frac != 0 || biased <= 1;
        const uint64_t out = c & 1, cb = c << 2;
        k = KOVA_FLOOR_SHIFT(q * INT64_C(661971961083) - (regular ? 0 : INT64_C(274743187321)), 41);
        const int h = q + KOVA_FLOG2_POW10(-k) + 2;
        // g for e = -k: the one held before it times 5^d, shifted to 126 bits, then fixed.
        const int e = -k, i = e + 292, d = i % 27;
        const uint64_t *base = kova_g_base[i / 27];
        const int shift = KOVA_FLOG2_POW10(e) - KOVA_FLOG2_POW10(e - d) - d;
        const unsigned __int128 lo = (unsigned __int128)base[1] * kova_pow5[d];
        const unsigned __int128 hi = (unsigned __int128)base[0] * kova_pow5[d] + (lo >> 64);
        const unsigned __int128 g =
            (hi << (64 - shift) | (uint64_t)lo >> shift) + (kova_g_fix[i / 32] >> (i % 32 * 2) & 3) + 1;
        // `v`, the value below and the one above, times 4 / 10^k, rounded to odd: cp g / 2^127,
        // as the paper's 64-bit steps compute it.
        const uint64_t g1 = (uint64_t)(g >> 63), g0 = (uint64_t)g & INT64_MAX;
        const uint64_t cps[3] = {cb << h, (cb - (regular ? 2 : 1)) << h, (cb + 2) << h};
        uint64_t vs[3];
        for (int j = 0; j < 3; j++) {
            const unsigned __int128 y = (unsigned __int128)g1 * cps[j];
            const uint64_t z = ((uint64_t)y >> 1) + (uint64_t)((unsigned __int128)g0 * cps[j] >> 64);
            vs[j] = ((uint64_t)(y >> 64) + (z >> 63)) | ((z & INT64_MAX) + INT64_MAX) >> 63;
        }
        // `v` is in [s, s + 1] 10^k, and so is one that reads back, or both: one with a digit
        // less is first, s or s + 1 rounded to a multiple of 10. (Java asks s >= 100, as it
        // writes 2 digits at least.)
        const uint64_t vb = vs[0], below = vs[1] + out, above = vs[2];
        s = vb >> 2;
        const uint64_t s10 = s / 10 * 10;
        const bool in10 = below <= s10 << 2, in10_up = ((s10 + 10) << 2) + out <= above;
        const bool in = below <= s << 2, in_up = ((s + 1) << 2) + out <= above;
        if (s >= 10 && in10 != in10_up) {
            s = in10 ? s10 : s10 + 10;
        } else if (in != in_up) {
            s += in_up;
        } else {
            s += vb > 4 * s + 2 || (vb == 4 * s + 2 && (s & 1));
        }
    }
    // Drop the zeros at its end, up to 17 of them: 8 at a time, then 4, 2 and 1. How many are left
    // is hard to predict, so those three steps choose without a branch.
    if (s % 10 == 0 && s != 0) {
        for (; s % 100000000 == 0; k += 8) s /= 100000000;
        static const uint16_t tens[3] = {10000, 100, 10};
        for (int j = 0; j < 3; j++) {
            const uint64_t q = s / tens[j];
            const bool whole = q * tens[j] == s;
            s = whole ? q : s;
            k += whole ? 4 >> j : 0;
        }
    }
    *digits = s;
    *exp = k;
    return raw >> (single ? 31 : 63);
}

// Writes a float as the shortest decimal that reads back as the same value: `5.0`, `0.1`,
// `1e-5` and `1e300`. `omit_dot_zero` leaves off the literal marker in `5.0`. From 1e-4 up
// to 1e16 the digits are written out, as Python does. `single` is for an `f32`, whose value
// is read back as an `f32`. Inline, so that a program that writes no float doesn't compile it.
KOVA_FN void kova_fmt_float(kova_string *o, double v, bool single, bool omit_dot_zero) {
    if (v != v || __builtin_isinf(v)) {
        kova_text_puts(o, v != v ? "nan" : v < 0 ? "-inf" : "inf");
        return;
    }
    uint64_t s;
    int k;
    const bool neg = kova_shortest(v, single, &s, &k);
    // The digits: `n`, the first of them at 10^x.
    const int n = (int)kova_decimal_digits(s);
    const int x = k + n - 1;
    const bool sci = x < -4 || x >= 16;
    if (!sci && x < 0) {
        kova_fmt_int(o, neg, 0);
        kova_text_put(o, ".000", (size_t)-x);
        kova_fmt_int(o, false, s);
        return;
    }
    // `s` as `whole.fraction`, `after` digits after the `.` and one or more before it.
    const int after = sci ? n - 1 : -k;
    if (after > 0) {
        const size_t size = (size_t)n + 1 + neg;
        if (o->len + size >= o->cap) kova_os_string_reserve(o, size, "a value being formatted");
        o->len += size;
        char *p = (char *)o->ptr + o->len;
        *p = 0;
        int left = after;
        for (; left >= 2; left -= 2, s /= 100) {
            p -= 2;
            kova_decimal_pair(p, (unsigned)(s % 100));
        }
        if (left != 0) {
            *--p = (char)('0' + s % 10);
            s /= 10;
        }
        *--p = '.';
        kova_decimal(p, neg, s);
    } else {
        // `s` times 10^-after is below 10^16.
        kova_fmt_int(o, neg, s * kova_decimal_power[-after]);
        if (!sci && !omit_dot_zero) kova_text_put(o, ".0", 2);
    }
    if (sci) {
        kova_text_putc(o, 'e');
        kova_fmt_int(o, x < 0, (uint64_t)(x < 0 ? -x : x));
    }
}

// The powers of ten a double holds exactly: 10^22 = 2^22 5^22, and 5^22 < 2^53.
static const double kova_exact_pow10[23] = {
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

// 10^q for q from -351 to 308, its first 128 bits, rounded down: floor(10^q 2^(127 - floor(log2
// 10^q))). One in 27 is held, for q = -351 + 27 j; the others are that times 5^d, its first 128
// bits, plus 0 to 2 held in `kova_pow10_fix`, 2 bits each. (Starting at -351 puts 10^0, which
// is a power of 2, among the held ones: a product below one would have a bit less.)
static const uint64_t kova_pow10_base[25][2] = {
    {0x8049a4ac0c5811ae, 0x205b896d777d6278}, {0xcf42894a5dce35ea, 0x52064cac828675b9},
    {0xa76c582338ed2621, 0xaf2af2b80af6f24e}, {0x873e4f75e2224e68, 0x5a7744a6e804a291},
    {0xda7f5bf590966848, 0xaf39a475506a899e}, {0xb080392cc4349dec, 0xbd8d794d96aacfb3},
    {0x8e938662882af53e, 0x547eb47b7282ee9c}, {0xe65829b3046b0afa, 0x0cb4a5a3112a5112},
    {0xba121a4650e4ddeb, 0x92f34d62616ce413}, {0x964e858c91ba2655, 0x3a6a07f8d510f86f},
    {0xf2d56790ab41c2a2, 0xfae27299423fb9c3}, {0xc428d05aa4751e4c, 0xaa97e14c3c26b886},
    {0x9e74d1b791e07e48, 0x775ea264cf55347d}, {0x8000000000000000, 0x0000000000000000},
    {0xcecb8f27f4200f3a, 0x0000000000000000}, {0xa70c3c40a64e6c51, 0x999090b65f67d924},
    {0x86f0ac99b4e8dafd, 0x69a028bb3ded71a3}, {0xda01ee641a708de9, 0xe80e6f4820cc9495},
    {0xb01ae745b101e9e4, 0x5ec05dcff72e7f8f}, {0x8e41ade9fbebc27d, 0x14588f13be847307},
    {0xe5d3ef282a242e81, 0x8f1668c8a86da5fa}, {0xb9a74a0637ce2ee1, 0x6d953e2bd7173692},
    {0x95f83d0a1fb69cd9, 0x4abdaf101564f98e}, {0xf24a01a73cf2dccf, 0xbc633b39673c8cec},
    {0xc3b8358109e84f07, 0x0a862f80ec4700c8},
};
static const uint64_t kova_pow10_fix[21] = {
    0x0011555555455550, 0x0001051414005404, 0x5565115040140005, 0x50151151045a5595,
    0x5456594955550415, 0x0111041500144105, 0x0000401000550041, 0x55a5550000000000,
    0x0001410045965545, 0x5104541455500040, 0x1151441546551455, 0x0000000000000000,
    0x0000000000000000, 0x9695556400000000, 0x5555551554165a65, 0x5554515154454140,
    0x5040004404000041, 0x1411155151555455, 0x0000000550511054, 0x0010010000000040,
    0x0000000000000000,
};

KOVA_FN unsigned __int128 kova_pow10_128(int q) {
    const int i = q + 351, d = i % 27;
    const uint64_t *base = kova_pow10_base[i / 27];
    // base 5^d: `hi` its first 128 bits but `s`, `lo` the last 64.
    const unsigned __int128 lo = (unsigned __int128)base[1] * kova_pow5[d];
    const unsigned __int128 hi = (unsigned __int128)base[0] * kova_pow5[d] + (lo >> 64);
    const uint64_t top = (uint64_t)(hi >> 64);
    const int s = top ? 64 - __builtin_clzll(top) : 0;
    return (hi << (64 - s) | (uint64_t)lo >> s) + (kova_pow10_fix[i / 32] >> (i % 32 * 2) & 3);
}

// The bits of the double nearest to `w 10^q`, `w` not 0, `q` from -342 to 308, by Eisel and
// Lemire's method (Lemire, "Number parsing at a gigabyte per second", 2021); 0 where it can't
// tell: a value at or too near the halfway point between two doubles, or one outside the normal
// doubles. `w`, shifted to start at bit 63, times the first 64 bits of 10^q is below the exact
// product by less than `w`, one unit of its high half `hi`, whose first 54 bits round to the
// double's 53: they decide unless `hi` ends in nine 1s and `lo + w` carries into it, which
// the next 64 bits of 10^q may settle.
KOVA_FN uint64_t kova_eisel_lemire(uint64_t w, int q) {
    const unsigned __int128 p = kova_pow10_128(q);
    const int z = __builtin_clzll(w);
    w <<= z;
    const unsigned __int128 x = (unsigned __int128)w * (uint64_t)(p >> 64);
    uint64_t hi = (uint64_t)(x >> 64), lo = (uint64_t)x;
    if ((hi & 0x1ff) == 0x1ff && lo + w < w) {
        const unsigned __int128 y = (unsigned __int128)w * (uint64_t)p;
        const uint64_t mid = lo + (uint64_t)(y >> 64);
        hi += mid < lo;
        lo = mid;
        if ((hi & 0x1ff) == 0x1ff && lo == UINT64_MAX && (uint64_t)y + w < w) return 0;
    }
    // `hi` starts at bit 63 or 62; its first 54 bits are the double's 53 and the one that rounds.
    const int top = (int)(hi >> 63);
    uint64_t mant = hi >> (top + 9);
    int exp = KOVA_FLOG2_POW10(q) + 64 - z + 1023 - (1 - top);
    // Exactly halfway, as far as these bits tell, and rounding to even would go down.
    if (lo == 0 && (hi & 0x1ff) == 0 && (mant & 3) == 1) return 0;
    mant = (mant + (mant & 1)) >> 1;
    if (mant >> 53) {
        mant >>= 1;
        exp++;
    }
    if (exp <= 0 || exp >= 0x7ff) return 0;
    return (uint64_t)exp << 52 | (mant & ((UINT64_C(1) << 52) - 1));
}

// What the two faster ways can't tell is read from the text's digits as an exact decimal,
// 0.d[0] d[1]... 10^dp, scaled by powers of 2 until its first 53 bits are a whole number, then
// rounded (Nigel Tao's "simple decimal conversion", as Go's `strconv` does). It keeps 800
// digits and whether one past them isn't 0, `more`: a halfway point between two doubles has at
// most 767 significant digits, so that decides each. `d[0]` isn't 0, nor `d[nd - 1]`; `d` has
// room for the 19 digits a shift left by 60 bits adds.
#define KOVA_DECIMAL_DIGITS 800
struct kova_decimal {
    int64_t dp;
    int nd;
    bool more;
    uint8_t d[KOVA_DECIMAL_DIGITS + 19];
};

KOVA_FN void kova_decimal_trim(struct kova_decimal *a) {
    while (a->nd > 0 && a->d[a->nd - 1] == 0) a->nd--;
}

// Adds the `n` digits at `p`, before the point (`whole`) or after it.
KOVA_FN void kova_decimal_add(struct kova_decimal *a, const uint8_t *p, size_t n, bool whole) {
    for (size_t i = 0; i < n; i++) {
        const uint8_t c = (uint8_t)(p[i] - '0');
        if (a->nd == 0 && c == 0) {
            a->dp -= !whole;
            continue;
        }
        if (a->nd < KOVA_DECIMAL_DIGITS) {
            a->d[a->nd++] = c;
        } else {
            a->more |= c != 0;
        }
        a->dp += whole;
    }
}

// Divides by 2^k, k from 1 to 60, so that `n` below 10 2^k fits.
KOVA_FN void kova_decimal_shr(struct kova_decimal *a, int k) {
    const uint64_t mask = (UINT64_C(1) << k) - 1;
    int r = 0, w = 0;
    uint64_t n = 0;
    // The first digits, enough for one of the result's.
    for (; n >> k == 0; r++) n = n * 10 + (r < a->nd ? a->d[r] : 0);
    a->dp -= r - 1;
    for (; r < a->nd; r++) {
        a->d[w++] = (uint8_t)(n >> k);
        n = (n & mask) * 10 + a->d[r];
    }
    for (; n != 0; n = (n & mask) * 10) {
        if (w < KOVA_DECIMAL_DIGITS) {
            a->d[w++] = (uint8_t)(n >> k);
        } else {
            a->more |= n >> k != 0;
        }
    }
    a->nd = w;
    kova_decimal_trim(a);
}

// Multiplies by 2^k, k from 1 to 60: the digits are written from the last, 19 places on.
KOVA_FN void kova_decimal_shl(struct kova_decimal *a, int k) {
    int r = a->nd, w = a->nd + 19;
    uint64_t n = 0;
    while (r > 0) {
        n += (uint64_t)a->d[--r] << k;
        a->d[--w] = (uint8_t)(n % 10);
        n /= 10;
    }
    for (; n != 0; n /= 10) a->d[--w] = (uint8_t)(n % 10);
    const int nd = a->nd + 19 - w;
    a->dp += nd - a->nd;
    a->nd = nd < KOVA_DECIMAL_DIGITS ? nd : KOVA_DECIMAL_DIGITS;
    for (int i = a->nd; i < nd; i++) a->more |= a->d[w + i] != 0;
    memmove(a->d, a->d + w, (size_t)a->nd);
    kova_decimal_trim(a);
}

// A shift toward [1/2, 1) from 10^(dp-1) up to 10^dp that doesn't pass 1 going up: at most
// |dp| log2 10 bits, and 60.
KOVA_FN int kova_decimal_step(int64_t dp) {
    const int64_t m = dp < 0 ? -dp : dp;
    return m == 0 ? 1 : m >= 19 ? 60 : (int)(m * 3321 / 1000);
}

// The bits of the double nearest to the digits' value, an infinity's past the largest.
__attribute__((noinline, unused)) static uint64_t kova_parse_decimal(
    const uint8_t *whole, size_t wholes, const uint8_t *frac, size_t fracs, int64_t exp) {
    const uint64_t inf = UINT64_C(0x7ff) << 52;
    struct kova_decimal a;
    a.dp = 0;
    a.nd = 0;
    a.more = false;
    kova_decimal_add(&a, whole, wholes, true);
    kova_decimal_add(&a, frac, fracs, false);
    kova_decimal_trim(&a);
    a.dp += exp;
    if (a.nd == 0 || a.dp < -330) return 0;
    if (a.dp > 310) return inf;
    // To [1/2, 1) times 2^e2, so the double is in [1, 2) 2^(e2 - 1).
    int e2 = 0;
    while (a.dp > 0) {
        const int k = kova_decimal_step(a.dp);
        kova_decimal_shr(&a, k);
        e2 += k;
    }
    while (a.dp < 0 || (a.dp == 0 && a.d[0] < 5)) {
        const int k = kova_decimal_step(a.dp);
        kova_decimal_shl(&a, k);
        e2 -= k;
    }
    int e = e2 - 1;
    // A subnormal: the first bits are those of 2^-1074 and up.
    while (e < -1022) {
        const int k = -1022 - e < 60 ? -1022 - e : 60;
        kova_decimal_shr(&a, k);
        e += k;
    }
    if (e > 1023) return inf;
    // 53 bits, the point after them, rounded to even.
    kova_decimal_shl(&a, 53);
    uint64_t mant = 0;
    if (a.dp >= 0) {
        for (int64_t i = 0; i < a.dp; i++) mant = mant * 10 + (i < a.nd ? a.d[i] : 0);
        if (a.dp < a.nd) {
            const uint8_t c = a.d[a.dp];
            mant += c > 5 || (c == 5 && (a.dp + 1 < a.nd || a.more || (mant & 1)));
        }
    }
    if (mant >> 53) {
        mant >>= 1;
        e++;
        if (e > 1023) return inf;
    }
    if (!(mant >> 52)) return mant;
    return (uint64_t)(e + 1023) << 52 | (mant & ((UINT64_C(1) << 52) - 1));
}

// Reads the digits at `*p`: returns how many, and adds them to `*m`, the value of the first
// 19 significant ones (those from the first that isn't 0), and to `*sig`, how many
// significant ones there are; sets `*dropped` where one past the 19th isn't 0.
KOVA_FN size_t kova_parse_digits(const uint8_t **p, const uint8_t *end, uint64_t *m, size_t *sig,
                                 bool *dropped) {
    const uint8_t *at = *p;
    for (; *p < end && **p >= '0' && **p <= '9'; (*p)++) {
        if (*m == 0 && **p == '0') continue;
        if (++*sig <= 19) {
            *m = *m * 10 + (uint64_t)(**p - '0');
        } else {
            *dropped |= **p != '0';
        }
    }
    return (size_t)(*p - at);
}

// `f64.parse(s)`: the value of `s` when it is `-?digits(.digits)?([eE][+-]?digits)?`,
// correctly rounded, so an underflow gives a subnormal or 0. NaN stands for null: for any
// other text, and for one that rounds to an infinity. An exponent past 10^15 is held there:
// the value is an infinity or 0 long before.
// The text is `m 10^e`, `m` its first 19 significant digits; with `dropped`, between that and
// `(m + 1) 10^e`. Three ways, each taken where the one before can't tell:
// - `m` below 2^53 and `e` at most 22 either way: `m` and 10^|e| are exact doubles, so `m *
//   10^e` or `m / 10^-e` is one correctly rounded operation, the value itself (Clinger, "How to
//   read floating point numbers accurately", 1990), only where arithmetic is done in double,
//   not x87's wider registers.
// - Eisel-Lemire on `m` and `e`, and on `m + 1` where digits were dropped: where both give one
//   double, the text does too.
// - The exact decimal of every digit.
KOVA_FN double kova_parse_f64(kova_string s) {
    const uint8_t *p = s.ptr, *end = s.ptr + s.len;
    const bool minus = p < end && *p == '-';
    p += minus;
    uint64_t m = 0;
    size_t sig = 0;
    bool dropped = false;
    const uint8_t *int_at = p;
    const size_t ints = kova_parse_digits(&p, end, &m, &sig, &dropped);
    bool ok = ints > 0;
    const uint8_t *frac_at = p;
    size_t fracs = 0;
    if (ok && p < end && *p == '.') {
        frac_at = ++p;
        fracs = kova_parse_digits(&p, end, &m, &sig, &dropped);
        ok = fracs > 0;
    }
    int64_t exp = 0;
    if (ok && p < end && (*p == 'e' || *p == 'E')) {
        p++;
        const bool neg = p < end && *p == '-';
        if (p < end && (*p == '-' || *p == '+')) p++;
        const uint8_t *digits = p;
        for (; p < end && *p >= '0' && *p <= '9'; p++) {
            if (exp < 1000000000000000) exp = exp * 10 + (*p - '0');
        }
        ok = p > digits;
        if (neg) exp = -exp;
    }
    if (!ok || p != end) return __builtin_nan("");
    const int64_t e = exp - (int64_t)fracs + (sig > 19 ? (int64_t)(sig - 19) : 0);
    double v;
// `defined`: an unknown name reads as 0 in `#if`, so without `<float.h>` the test would pass.
#if defined(FLT_EVAL_METHOD) && FLT_EVAL_METHOD == 0
    // Below 2^53, `m` has fewer than 19 digits: none was dropped.
    if (m >> 53 == 0 && e >= -22 && e <= 22) {
        v = e < 0 ? (double)m / kova_exact_pow10[-e] : (double)m * kova_exact_pow10[e];
        // Last, so `-0` is -0.0.
        return minus ? -v : v;
    }
#endif
    uint64_t bits = 0;
    // With `e` below -342, `m 10^e` is under 10^19 10^-343 = 10^-324, less than half the
    // smallest double, 5e-324, so 0; with `e` past 308 it is over the largest double.
    if (m != 0 && e >= -342) {
        if (e > 308) return __builtin_nan("");
        bits = kova_eisel_lemire(m, (int)e);
        if (dropped && bits != kova_eisel_lemire(m + 1, (int)e)) bits = 0;
        if (bits == 0) bits = kova_parse_decimal(int_at, ints, frac_at, fracs, exp);
        if (bits == UINT64_C(0x7ff) << 52) return __builtin_nan("");
    }
    memcpy(&v, &bits, sizeof v);
    return minus ? -v : v;
}

// `e` and `E` of a float, as Rust's `LowerExp` writes one: `1.5e3`, the shortest digits
// that read back as `v`, one before the point, as `${v}` writes them; with `places` >= 0,
// that many after the point, rounded as `.2` is, from C's `%.*e`. A NaN or an infinity is
// written as without the option.
KOVA_FN void kova_fmt_exp(kova_string *o, double v, bool single, int places, bool upper) {
    if (v != v || __builtin_isinf(v)) {
        kova_fmt_float(o, v, single, false);
        return;
    }
    int x;
    if (places < 0) {
        uint64_t s;
        const bool neg = kova_shortest(v, single, &s, &x);
        char buf[24];
        size_t at = sizeof buf;
        do {
            buf[--at] = (char)('0' + s % 10);
            s /= 10;
        } while (s != 0);
        x += (int)(sizeof buf - at) - 1;
        if (neg) kova_text_putc(o, '-');
        kova_text_putc(o, buf[at]);
        if (at + 1 < sizeof buf) kova_text_putc(o, '.');
        kova_text_put(o, buf + at + 1, sizeof buf - at - 1);
    } else {
        // `-d.` and 100 digits, then `e-308`.
        char buf[128];
        snprintf(buf, sizeof buf, "%.*e", places, v);
        char *e = strchr(buf, 'e');
        kova_text_put(o, buf, (size_t)(e - buf));
        x = atoi(e + 1);
    }
    kova_text_putc(o, upper ? 'E' : 'e');
    kova_fmt_int(o, x < 0, (uint64_t)(x < 0 ? -x : x));
}

// Pop one digit or a pair. Keep the division narrow once the remaining digits fit in a word.
KOVA_FN unsigned kova_fixed_pop(unsigned __int128 *n, uint64_t base) {
    const unsigned __int128 q = *n >> 64 ? *n / base : (uint64_t)*n / base;
    const unsigned r = (unsigned)(*n - q * base);
    *n = q;
    return r;
}

// The rounded integer counts units of 10^-places; split its digits at the point.
KOVA_FN void kova_fixed_digits(kova_string *o, unsigned __int128 n, bool neg, int places) {
    char buf[39 + 1 + 1]; // Up to 39 digits in 128 bits, plus point and sign.
    char *const end = buf + sizeof buf;
    char *p = end;
    if (places > 0) {
        if (places & 1) *--p = (char)('0' + kova_fixed_pop(&n, 10));
        for (int i = 0; i < places / 2; i++) {
            p -= 2;
            kova_decimal_pair(p, kova_fixed_pop(&n, 100));
        }
        *--p = '.';
    }
    while (n >= 100) {
        p -= 2;
        kova_decimal_pair(p, kova_fixed_pop(&n, 100));
    }
    if (n >= 10) {
        p -= 2;
        kova_decimal_pair(p, (unsigned)n);
    } else {
        *--p = (char)('0' + (unsigned)n);
    }
    if (neg) *--p = '-';
    kova_text_put(o, p, (size_t)(end - p));
}

KOVA_FN bool kova_fmt_fixed_exact(kova_string *o, uint64_t raw, int places) {
    if ((unsigned)places > 22 || fegetround() != FE_TONEAREST) return false;
    // Keep libc's decimal separator in C hosts that change the numeric locale.
    if (places > 0 && strcmp(kova_sys_decimal_point(), ".") != 0) return false;

    const int biased = (int)(raw >> 52) & 0x7ff;
    const uint64_t frac = raw & ((UINT64_C(1) << 52) - 1);
    const uint64_t m = biased ? frac | (UINT64_C(1) << 52) : frac;
    // Scale m * 2^e by 10^places: 5^22 < 2^52, so the product fits before shifting.
    const int shift = (biased ? biased - 1075 : -1074) + places;
    const unsigned __int128 scaled = (unsigned __int128)m * kova_pow5[places];
    unsigned __int128 n = 0;
    if (shift >= 0) {
        if (shift >= 128 || scaled > (~(unsigned __int128)0 >> shift)) return false;
        n = scaled << shift;
    } else if (shift > -128) {
        const int down = -shift;
        n = scaled >> down;
        const unsigned __int128 rest = scaled - (n << down);
        const unsigned __int128 half = (unsigned __int128)1 << (down - 1);
        n += rest > half || (rest == half && (n & 1));
    } // With at least 128 bits shifted out, the product is strictly below halfway.
    kova_fixed_digits(o, n, raw >> 63, places);
    return true;
}

// `${x:.2}`: a float with `places` digits after the `.`, rounded, as C's `%.*f` writes it.
// A NaN or an infinity is written as without the option.
KOVA_FN void kova_fmt_fixed(kova_string *o, double v, int places) {
    if (v != v || __builtin_isinf(v)) {
        kova_fmt_float(o, v, false, false);
        return;
    }
    uint64_t raw;
    memcpy(&raw, &v, sizeof raw);
    if (kova_fmt_fixed_exact(o, raw, places)) return;

    // Sign, 309 integral digits, the locale's point, up to 100 fractional digits, and NUL.
    char buf[1 + 309 + MB_LEN_MAX + 100 + 1];
    const int n = snprintf(buf, sizeof buf, "%.*f", places, v);
    if (n < 0 || (size_t)n >= sizeof buf) kova_panic("could not format a float", "a value being formatted");
    kova_text_put(o, buf, (size_t)n);
}

KOVA_FN void kova_fmt_f64(kova_string *o, double v) { kova_fmt_float(o, v, false, false); }
