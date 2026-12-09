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
    for (; s % 10 == 0 && s != 0; k++) s /= 10;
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
    int n = 1;
    for (uint64_t r = s; r >= 10; r /= 10) n++;
    const int x = k + n - 1;
    const bool sci = x < -4 || x >= 16;
    if (!sci && x < 0) {
        kova_fmt_int(o, neg, 0);
        kova_text_put(o, ".000", (size_t)-x);
        kova_fmt_int(o, false, s);
        return;
    }
    // `s` as `whole.fraction`, `after` digits after the `.`: the fraction is written after a 1,
    // which keeps its first zeros, and the `.` takes the place of that 1.
    const int after = sci ? n - 1 : -k;
    uint64_t p10 = 1;
    for (int i = 0; i < after; i++) p10 *= 10;
    for (int i = 0; i > after; i--) s *= 10;
    kova_fmt_int(o, neg, s / p10);
    if (after > 0) {
        const size_t at = o->len;
        kova_fmt_int(o, false, s % p10 + p10);
        ((char *)o->ptr)[at] = '.';
    } else if (!sci && !omit_dot_zero) {
        kova_text_put(o, ".0", 2);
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

// Reads the digits at `*p`: returns how many, and adds them to `*m`, the value of the first
// 15 significant ones, and to `*sig`, how many significant ones (those from the first that
// isn't 0) there are.
KOVA_FN size_t kova_parse_digits(const uint8_t **p, const uint8_t *end, uint64_t *m, size_t *sig) {
    const uint8_t *at = *p;
    for (; *p < end && **p >= '0' && **p <= '9'; (*p)++) {
        if (*m == 0 && **p == '0') continue;
        if (++*sig <= 15) *m = *m * 10 + (uint64_t)(**p - '0');
    }
    return (size_t)(*p - at);
}

// `f64.parse(s)`: the value of `s` when it is `-?digits(.digits)?([eE][+-]?digits)?`,
// correctly rounded, so an underflow gives a subnormal or 0. NaN stands for null: for any
// other text, and for one that rounds to an infinity. An exponent past 10^15 is held there:
// the value is an infinity or 0 long before.
// With at most 15 significant digits `m` and a decimal exponent `e` of at most 22 either
// way, `m` and 10^|e| are exact doubles, so `m * 10^e` or `m / 10^-e` is one correctly
// rounded operation, the value itself (Clinger, "How to read floating point numbers
// accurately", 1990): only where arithmetic is done in double, not x87's wider registers.
// Else `strtod`, which takes more (whitespace, `+`, `inf`, `nan`, hex) and reads the
// locale's decimal point, is given a NUL-ended copy with no `.`, its exponent moved by the
// digits after the point: `-12.5e3` is read as `-125e2`.
KOVA_FN double kova_parse_f64(kova_string s, const char *at) {
    const uint8_t *p = s.ptr, *end = s.ptr + s.len;
    const bool minus = p < end && *p == '-';
    p += minus;
    uint64_t m = 0;
    size_t sig = 0;
    const uint8_t *int_at = p;
    const size_t ints = kova_parse_digits(&p, end, &m, &sig);
    bool ok = ints > 0;
    const uint8_t *frac_at = p;
    size_t fracs = 0;
    if (ok && p < end && *p == '.') {
        frac_at = ++p;
        fracs = kova_parse_digits(&p, end, &m, &sig);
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
    const int64_t e = exp - (int64_t)fracs;
// `defined`: an unknown name reads as 0 in `#if`, so without `<float.h>` the test would pass.
#if defined(FLT_EVAL_METHOD) && FLT_EVAL_METHOD == 0
    if (sig <= 15 && e >= -22 && e <= 22) {
        const double v = e < 0 ? (double)m / kova_exact_pow10[-e] : (double)m * kova_exact_pow10[e];
        // Last, so `-0` is -0.0.
        return minus ? -v : v;
    }
#endif
    // The copy holds the sign and digits, then `e`, a sign and at most 20 digits.
    const size_t len = minus + ints + fracs;
    char small[96];
    char *buf = len + 24 <= sizeof small ? small : kova_alloc(len + 24, at);
    buf[0] = '-';
    memcpy(buf + minus, int_at, ints);
    memcpy(buf + minus + ints, frac_at, fracs);
    snprintf(buf + len, 24, "e%lld", (long long)e);
    double v = strtod(buf, NULL);
    if (__builtin_isinf(v)) v = __builtin_nan("");
    if (buf != small) free(buf);
    return v;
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

// `${x:.2}`: a float with `places` digits after the `.`, rounded, as C's `%.*f` writes it.
// A NaN or an infinity is written as without the option.
KOVA_FN void kova_fmt_fixed(kova_string *o, double v, int places) {
    if (v != v || __builtin_isinf(v)) {
        kova_fmt_float(o, v, false, false);
        return;
    }
    const int n = snprintf(NULL, 0, "%.*f", places, v);
    kova_string_reserve(o, (size_t)n, "a value being formatted");
    snprintf((char *)o->ptr + o->len, (size_t)n + 1, "%.*f", places, v);
    o->len += (size_t)n;
}

KOVA_FN void kova_fmt_f64(kova_string *o, double v) { kova_fmt_float(o, v, false, false); }
