// What `std`'s C and the runtime's own functions on text and numbers give, on edge values and on random ones: a
// line for each function, with a hash of all its results. It checks nothing itself. Built for two targets, it must
// print the same on both; `tools/runtime_browser.py` compares a page's with this machine's. A code path that only
// one target has isn't seen by its result: which one an AES key was expanded for, how far a CPU's CRC went.
//
// With a function's name as argument it prints each result of that one instead, to find where two differ.
#include "object.c"

#include <math.h>
#include <stdio.h>

#include "checksum/c.h"
#include "crypto/c.h"
#include "math/c.h"
#include "password_kdf/c.h"

static uint64_t state;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state * UINT64_C(0x9e3779b97f4a7c15);
}
// No two in one expression: compilers differ in which goes first.
static size_t below(size_t n) { return (size_t)(next() >> 32) % n; }
static void fill(void *p, size_t n) {
    for (size_t i = 0; i < n; i++) ((uint8_t *)p)[i] = (uint8_t)(next() >> 56);
}

// ── Results ─────────────────────────────────────────────────────────────────────────────────
static const char *wanted, *name;
static uint64_t hash;
static unsigned results;

// The random numbers start anew with each function, so that one alone sees the same.
static void begin(const char *function) {
    name = function;
    hash = UINT64_C(0xcbf29ce484222325);
    results = 0;
    state = UINT64_C(0x8afc34e562d19b07);
}

static void give(const void *p, size_t n) {
    const uint8_t *bytes = p;
    const bool shown = wanted != NULL && strcmp(wanted, name) == 0;
    if (shown) printf("%s %u ", name, results);
    for (size_t i = 0; i < n; i++) {
        hash = (hash ^ bytes[i]) * UINT64_C(0x100000001b3);
        if (shown) printf("%02x", (unsigned)bytes[i]);
    }
    if (shown) printf("\n");
    results++;
}

static void give_u64(uint64_t v) { give(&v, sizeof v); }

// Which NaN a computation gives is open.
static void give_f64(double v) {
    if (isnan(v)) v = NAN;
    give(&v, sizeof v);
}

static void end(void) {
    if (wanted == NULL) printf("%s: %u results, %016llx\n", name, results, (unsigned long long)hash);
}

// ── Math ────────────────────────────────────────────────────────────────────────────────────
static const double EDGES[] = {
    0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 2.0, -2.0, 1.5, 3.0, 10.0, 100.0, 1e15, 1e16, 1e22, 1e23, 1e-5, 1e-7, 1e300, 1e-300,
    0x1p-1074, -0x1p-1074, 0x1p-1022, 0x0.fffffffffffffp-1022, 0x1.fffffffffffffp1023, -0x1.fffffffffffffp1023,
    INFINITY, -INFINITY, NAN, 0x1.fffffffffffffp-1, 0x1.0000000000001p0, 0x1p52, 0x1p53, 0x1.0000000000001p53, 0x1p31,
    0x1p32, 4294967295.0, 2147483647.0, -2147483648.0, 0x1p63, 0x1p64, 0x1.921fb54442d18p1, 0x1.921fb54442d18p0,
    0x1.921fb54442d18p-1, 0x1.2d97c7f3321d2p2, 0x1.5fdbbe9bba775p-1, 0x1.921fb54442d18p20, 0x1.6ac5b262ca1ffp849,
    0x1.62e42fefa39efp9, 0x1.62e42fefa39fp9, -0x1.6232bdd7abcd2p9, -0x1.74910d52d3051p9, 1024.0, -1074.0, -1075.0, 0.1, 0.3,
    123456789.0, 5e-324, 2.2250738585072011e-308, 9007199254740993.0, 0.000001, 9.9999e-7, 1e21, 999999999999999868928.0,
};
enum { EDGE_COUNT = sizeof EDGES / sizeof *EDGES, MATH = 20000 };

// Of any size, of a middle one, and of one near 1.
static double number(size_t i) {
    if (i < EDGE_COUNT) return EDGES[i];
    uint64_t bits = next();
    if (i % 3 != 0) bits = (bits & ~(UINT64_C(0x7ff) << 52)) | (1023 - (i % 3 == 1 ? 32 : 4) + (uint64_t)below(i % 3 == 1 ? 64 : 8)) << 52;
    double v;
    memcpy(&v, &bits, sizeof v);
    return v;
}

static void test_math(void) {
    static const struct { const char *name; double (*of)(double); } ONE[] = {
#define F(f) {#f, kova_math_##f}
        F(sin), F(cos), F(tan), F(asin), F(acos), F(atan), F(sinh), F(cosh), F(tanh), F(asinh), F(acosh), F(atanh), F(exp),
        F(exp2), F(expm1), F(log), F(log2), F(log10), F(log1p), F(cbrt),
        {"floor", floor}, {"ceil", ceil}, {"trunc", trunc}, {"rint", rint}, {"round", round},
#undef F
    };
    static const struct { const char *name; double (*of)(double, double); } TWO[] = {
        {"atan2", kova_math_atan2}, {"hypot", kova_math_hypot}, {"pow", kova_math_pow}, {"rem", kova_native_rem_f64},
    };
    for (size_t f = 0; f < sizeof ONE / sizeof *ONE; f++) {
        begin(ONE[f].name);
        for (size_t i = 0; i < MATH; i++) give_f64(ONE[f].of(number(i)));
        end();
    }
    for (size_t f = 0; f < sizeof TWO / sizeof *TWO; f++) {
        begin(TWO[f].name);
        for (size_t i = 0; i < EDGE_COUNT; i++)
            for (size_t j = 0; j < EDGE_COUNT; j++) give_f64(TWO[f].of(EDGES[i], EDGES[j]));
        for (size_t i = EDGE_COUNT; i < MATH; i++) {
            const double x = number(i);
            give_f64(TWO[f].of(x, number(i)));
        }
        end();
    }
    begin("fma");
    for (size_t i = 0; i < MATH; i++) {
        const double x = number(i), y = number(i % 2 == 0 ? below(EDGE_COUNT) : i);
        give_f64(fma(x, y, i % 4 == 1 ? -x * y : number(i)));
    }
    end();
    begin("rem_f32");
    for (size_t i = 0; i < MATH; i++) {
        const float x = (float)number(i);
        give_f64((double)kova_native_rem_f32(x, (float)number(below(2 * EDGE_COUNT))));
    }
    end();
}

// ── Checksums and hashes ────────────────────────────────────────────────────────────────────
static uint8_t in[70000], out[70000], key[256];

// Around each block's end, then further apart.
static size_t length(size_t i) { return i < 300 ? i : below(5000); }

typedef size_t (*checksum)(uint32_t *, const uint8_t *, size_t);
static void test_checksum(const char *function, checksum of, uint32_t poly) {
    begin(function);
    for (size_t i = 0; i < 400; i++) {
        const size_t n = length(i), from = below(9);
        fill(in, from + n);
        uint32_t crc = (uint32_t)next();
        for (size_t at = of(&crc, in + from, n); at < n; at++) {
            crc ^= in[from + at];
            for (int bit = 0; bit < 8; bit++) crc = crc >> 1 ^ (crc & 1 ? poly : 0);
        }
        give(&crc, sizeof crc);
    }
    end();
}

// A stream's count at a word's end, where the one before is of 32 bits, and at the most a hash takes.
static const uint64_t TOTALS[] = {
    0, 63, 64, 127, 128, UINT32_MAX - 128, UINT32_MAX - 63, UINT32_MAX, UINT64_C(1) << 32, (UINT64_C(1) << 32) + 77,
    (UINT64_C(1) << 40) + 5, (UINT64_C(1) << 61) - 200, (UINT64_C(1) << 61) - 1,
};

#define TEST_HASH(hash_name, word, words_n, tail_n, size)                                                 \
    static void test_##hash_name(void) {                                                                  \
        begin(#hash_name);                                                                                \
        for (size_t i = 0; i < 400; i++) {                                                                \
            const size_t n = length(i);                                                                   \
            fill(in, n);                                                                                  \
            kova_crypto_##hash_name(in, n, out);                                                          \
            give(out, size);                                                                              \
        }                                                                                                 \
        end();                                                                                            \
        begin(#hash_name "_stream");                                                                      \
        for (size_t i = 0; i < 400; i++) {                                                                \
            word words[words_n];                                                                          \
            uint8_t tail[tail_n] = {0};                                                                   \
            uint64_t total = 0;                                                                           \
            kova_crypto_##hash_name##_init(words);                                                        \
            if (i % 4 == 0) {                                                                             \
                total = TOTALS[i / 4 % (sizeof TOTALS / sizeof *TOTALS)];                                 \
                fill(tail, tail_n);                                                                       \
            }                                                                                             \
            for (size_t k = below(6); k > 0 && total != UINT64_MAX; k--) {                                \
                const size_t n = length(below(400));                                                      \
                fill(in, n);                                                                              \
                total = kova_crypto_##hash_name##_update(words, tail, total, in, n);                      \
                give_u64(total);                                                                          \
            }                                                                                             \
            if (total == UINT64_MAX) continue;                                                            \
            kova_crypto_##hash_name##_digest(words, tail, total, out);                                    \
            give(out, size);                                                                              \
        }                                                                                                 \
        end();                                                                                            \
    }
TEST_HASH(sha256, uint32_t, 8, 64, 32)
TEST_HASH(sha384, uint64_t, 8, 128, 48)
TEST_HASH(sha512, uint64_t, 8, 128, 64)
TEST_HASH(sha1, uint32_t, 5, 64, 20)
TEST_HASH(md5, uint32_t, 4, 64, 16)

static void test_keyed(void) {
    static const struct { const char *name; void (*of)(const uint8_t *, size_t, const uint8_t *, size_t, uint8_t *); size_t size; } HMAC[] = {
        {"hmac_sha1", kova_crypto_hmac_sha1, 20}, {"hmac_sha256", kova_crypto_hmac_sha256, 32},
        {"hmac_sha384", kova_crypto_hmac_sha384, 48}, {"hmac_sha512", kova_crypto_hmac_sha512, 64},
    };
    for (size_t f = 0; f < sizeof HMAC / sizeof *HMAC; f++) {
        begin(HMAC[f].name);
        for (size_t i = 0; i < 400; i++) {
            const size_t n = length(i);
            fill(in, n);
            fill(key, sizeof key);
            HMAC[f].of(key, i % sizeof key, in, n, out);
            give(out, HMAC[f].size);
        }
        end();
    }
    static const struct { const char *name; int32_t (*of)(const uint8_t *, size_t, const uint8_t *, size_t, uint8_t *, size_t); size_t most; } HKDF[] = {
        {"hkdf_sha256", kova_crypto_hkdf_expand_sha256, 255 * 32}, {"hkdf_sha384", kova_crypto_hkdf_expand_sha384, 255 * 48},
        {"hkdf_sha512", kova_crypto_hkdf_expand_sha512, 255 * 64},
    };
    for (size_t f = 0; f < sizeof HKDF / sizeof *HKDF; f++) {
        begin(HKDF[f].name);
        for (size_t i = 0; i < 200; i++) {
            const size_t info = i == 0 ? 65536 : i == 1 ? 65537 : below(300);
            const size_t n = i == 2 ? HKDF[f].most : i == 3 ? HKDF[f].most + 1 : below(400);
            fill(in, info);
            fill(key, sizeof key);
            const int32_t status = HKDF[f].of(key, i % sizeof key, in, info, out, n);
            give(&status, sizeof status);
            if (status == 0) give(out, n);
        }
        end();
    }
}

// ── Sealing ─────────────────────────────────────────────────────────────────────────────────
typedef int32_t (*cipher)(const uint8_t *, const uint8_t *, const uint8_t *, size_t, const uint8_t *, size_t, uint8_t *);
static void test_aead(const char *function, void (*expand)(const uint8_t *, uint8_t *), cipher seal, cipher open) {
    static uint8_t opened[sizeof out];
    begin(function);
    for (size_t i = 0; i < 400; i++) {
        uint8_t nonce[12], aad[300], expanded[KOVA_CRYPTO_AES256GCM_EXPANDED];
        const size_t n = i == 0 ? 66000 : length(i), aad_n = below(sizeof aad);
        fill(key, 32);
        fill(nonce, sizeof nonce);
        fill(aad, sizeof aad);
        fill(in, n);
        if (expand != NULL) expand(key, expanded);
        const uint8_t *with = expand != NULL ? expanded : key;
        give_u64((uint64_t)seal(with, nonce, aad, aad_n, in, n, out));
        give(out, n + 16);
        give_u64((uint64_t)open(with, nonce, aad, aad_n, out, n + 16, opened));
        give(opened, n);
        give_u64((uint64_t)open(with, nonce, aad, aad_n, out, below(16), opened));
        out[below(n + 16)] ^= 1;
        give_u64((uint64_t)open(with, nonce, aad, aad_n, out, n + 16, opened));
    }
    end();
}

// ── Curves ──────────────────────────────────────────────────────────────────────────────────
static void from_hex(uint8_t *to, const char *hex) {
    for (; *hex != 0; hex += 2) {
        const char pair[3] = {hex[0], hex[1], 0};
        int byte = 0;
        for (int i = 0; i < 2; i++) byte = 16 * byte + (pair[i] <= '9' ? pair[i] - '0' : pair[i] - 'a' + 10);
        *to++ = (uint8_t)byte;
    }
}

static void test_curves(void) {
    begin("x25519");
    for (size_t i = 0; i < 60; i++) {
        uint8_t a[32], point[32];
        fill(a, 32);
        fill(point, 32);
        if (i < 8) memset(point, i % 2 == 0 ? 0 : 0xff, 32), point[0] = (uint8_t)(0xec + i);
        if (i == 0) memset(point, 0, 32);
        give_u64((uint64_t)kova_crypto_x25519_public(a, out));
        give(out, 32);
        give_u64((uint64_t)kova_crypto_x25519(a, point, out));
        give(out, 32);
    }
    end();

    begin("p256");
    for (size_t i = 0; i < 60; i++) {
        uint8_t a[32], b[32], a_point[64], b_point[64];
        fill(a, 32);
        fill(b, 32);
        if (i < 4) memset(a, i == 0 ? 0 : 0xff, 32);
        if (i == 1) memset(a, 0, 31), a[31] = 1;
        const int32_t status = kova_crypto_p256_public(a, a_point);
        give_u64((uint64_t)status);
        if (status != 0 || kova_crypto_p256_public(b, b_point) != 0) continue;
        give(a_point, 64);
        give_u64((uint64_t)kova_crypto_p256_ecdh(a, b_point, out));
        give(out, 32);
        give_u64((uint64_t)kova_crypto_p256_valid_point(a_point));
        a_point[below(64)] ^= 1;
        give_u64((uint64_t)kova_crypto_p256_valid_point(a_point));
    }
    end();

    // RFC 6979, A.2.5: SHA-256 of "sample".
    begin("p256_verify");
    uint8_t secret[32], point[64], digest[32], r[32], s[32];
    from_hex(secret, "c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721");
    from_hex(r, "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716");
    from_hex(s, "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    kova_crypto_p256_public(secret, point);
    kova_crypto_sha256((const uint8_t *)"sample", 6, digest);
    give_u64((uint64_t)kova_crypto_p256_verify(point, digest, r, s));
    for (size_t i = 0; i < 40; i++) {
        uint8_t *const at = (uint8_t *[]){point, digest, r, s}[i % 4] + below(32);
        const uint8_t was = *at;
        *at ^= (uint8_t)(1 << below(8));
        give_u64((uint64_t)kova_crypto_p256_verify(point, digest, r, s));
        *at = was;
    }
    end();

    static const struct { const char *name; int32_t (*to)(const uint64_t *, uint64_t *); void (*from)(const uint64_t *, uint64_t *);
                          void (*mul)(const uint64_t *, const uint64_t *, uint64_t *); void (*square)(const uint64_t *, uint64_t *); } P384[] = {
        {"p384", kova_crypto_p384_to_montgomery, kova_crypto_p384_from_montgomery, kova_crypto_p384_mul, kova_crypto_p384_square},
        {"p384_scalar", kova_crypto_p384_scalar_to_montgomery, kova_crypto_p384_scalar_from_montgomery, kova_crypto_p384_scalar_mul,
         kova_crypto_p384_scalar_square},
    };
    // The lower limbs of p and of the order n: the upper ones are all ones.
    static const uint64_t MODULUS[2][3] = {
        {0x00000000ffffffff, 0xffffffff00000000, 0xfffffffffffffffe}, {0xecec196accc52973, 0x581a0db248b0a77a, 0xc7634d81f4372ddf},
    };
    for (size_t f = 0; f < 2; f++) {
        begin(P384[f].name);
        for (size_t i = 0; i < 2000; i++) {
            uint64_t limbs[2][6], in_form[2][6], result[6];
            fill(limbs, sizeof limbs);
            // 0, 1 and two each side of the modulus.
            if (i < 6) {
                memset(limbs[0], i < 2 ? 0 : 0xff, sizeof limbs[0]);
                if (i >= 2) memcpy(limbs[0], MODULUS[f], sizeof MODULUS[f]);
                limbs[0][0] += i < 2 ? i : (uint64_t)i - 4;
            }
            const int32_t a = P384[f].to(limbs[0], in_form[0]), b = P384[f].to(limbs[1], in_form[1]);
            give_u64((uint64_t)a);
            if (a != 0 || b != 0) continue;
            give(in_form[0], sizeof result);
            P384[f].from(in_form[0], result);
            give(result, sizeof result);
            P384[f].mul(in_form[0], in_form[1], result);
            give(result, sizeof result);
            P384[f].square(in_form[0], result);
            give(result, sizeof result);
            if (f == 1) continue;
            kova_crypto_p384_add(in_form[0], in_form[1], result);
            give(result, sizeof result);
            kova_crypto_p384_sub(in_form[0], in_form[1], result);
            give(result, sizeof result);
        }
        end();
    }
}

static void test_mlkem(void) {
    static uint8_t public_key[1184], private_key[2400], text[1088];
    begin("mlkem768");
    for (size_t i = 0; i < 40; i++) {
        fill(key, 64);
        fill(text, sizeof text);
        give_u64((uint64_t)kova_crypto_mlkem768_keys(key, public_key, private_key));
        give(public_key, sizeof public_key);
        give(private_key, sizeof private_key);
        give_u64((uint64_t)kova_crypto_mlkem768_decapsulate(private_key, text, out));
        give(out, 32);
        private_key[1152 + below(1184)] ^= 1;
        give_u64((uint64_t)kova_crypto_mlkem768_decapsulate(private_key, text, out));
    }
    end();
}

// ── RSA ─────────────────────────────────────────────────────────────────────────────────────
typedef int32_t (*pss)(const uint8_t *, size_t, size_t, const uint8_t *, size_t, size_t, size_t, const uint8_t *, size_t, const uint8_t *, size_t);
typedef void (*hash_of)(const uint8_t *, size_t, uint8_t *);

// A signature under the exponent 1 is the encoded message itself (RFC 8017, 9.1.1), so any odd modulus has one.
static void pss_sign(hash_of of, size_t size, const uint8_t *text, size_t n, size_t salt, size_t bits, uint8_t *em) {
    const size_t em_n = (bits + 6) / 8, whole = (bits + 7) / 8, db_n = em_n - size - 1;
    memset(em, 0, whole);
    em += whole - em_n;
    uint8_t m[8 + 64 + 64] = {0};
    of(text, n, m + 8);
    fill(m + 8 + size, salt);
    of(m, 8 + size + salt, em + db_n);
    em[db_n - salt - 1] = 1;
    memcpy(em + db_n - salt, m + 8 + size, salt);
    uint8_t seed[64 + 4] = {0}, mask[64];
    memcpy(seed, em + db_n, size);
    for (size_t at = 0; at < db_n; at++) {
        if (at % size == 0) {
            seed[size + 3] = (uint8_t)(at / size);
            of(seed, size + 4, mask);
        }
        em[at] ^= mask[at % size];
    }
    em[0] &= (uint8_t)(0xff >> (8 * em_n - (bits - 1)));
    em[em_n - 1] = 0xbc;
}

static void test_rsa(void) {
    begin("rsa_power");
    for (size_t i = 0; i < 60; i++) {
        uint64_t n[129], base[129], result[129] = {0};
        const size_t len = i == 0 ? 31 : i == 1 ? 129 : i == 2 ? 128 : 32 + below(24);
        fill(n, sizeof n);
        fill(base, sizeof base);
        n[0] |= i % 7 != 0;
        n[len - 1] |= UINT64_C(1) << 63;
        base[len - 1] >>= i % 5 != 0;
        const uint64_t e = i % 3 == 0 ? 65537 : i % 3 == 1 ? 3 : next();
        const int32_t status = kova_crypto_rsa_power(n, base, len, e, i % 3 == 2 ? 64 : 17, result);
        give_u64((uint64_t)status);
        if (status == 0) give(result, 8 * len);
    }
    end();
    static const struct { const char *name; pss verify; hash_of of; size_t size; } PSS[] = {
        {"rsa_pss_sha256", kova_crypto_rsa_pss_verify_sha256, kova_crypto_sha256, 32},
        {"rsa_pss_sha384", kova_crypto_rsa_pss_verify_sha384, kova_crypto_sha384, 48},
        {"rsa_pss_sha512", kova_crypto_rsa_pss_verify_sha512, kova_crypto_sha512, 64},
    };
    for (size_t f = 0; f < sizeof PSS / sizeof *PSS; f++) {
        begin(PSS[f].name);
        for (size_t i = 0; i < 60; i++) {
            uint8_t n[1024], sig[1024];
            const size_t bits = i == 0 ? 8192 : 2048 + below(1100), size = (bits + 7) / 8, salt = below(PSS[f].size + 1);
            const size_t text = length(i);
            fill(n, size);
            n[0] = (uint8_t)((n[0] | 0x80) >> (8 * size - bits));
            n[size - 1] |= 1;
            fill(in, text);
            pss_sign(PSS[f].of, PSS[f].size, in, text, salt, bits, sig);
            const uint8_t one = 1;
            for (int bad = 0; bad < 3; bad++) {
                if (bad == 1) sig[below(size)] ^= 0x10;
                give_u64((uint64_t)PSS[f].verify(n, size, bits, &one, 1, 1, salt, in, text, sig, bad == 2 ? size - 1 : size));
            }
        }
        end();
    }
}

static void test_password(void) {
    begin("password_kdf");
    for (size_t i = 0; i < 60; i++) {
        uint64_t p = 1 + below(4), t = 1 + below(3), m = 8 * p + below(300);
        size_t salt = 8 + below(41), n = length(below(400));
        if (i == 0) m = 19456, t = 2, p = 1;
        if (i == 1) m = 8 * p - 1;
        if (i == 2) m = 262145;
        if (i == 3) m = (UINT64_C(1) << 32) + 64;
        if (i == 4) t = (UINT64_C(1) << 32) + 1;
        if (i == 5) p = (UINT64_C(1) << 32) + 1;
        if (i == 6) salt = 7;
        fill(in, n);
        fill(key, salt);
        memset(out, 0, 32);
        give_u64((uint64_t)kova_password_kdf_derive(in, n, key, salt, m, t, p, out));
        give(out, 32);
        give_u64((uint64_t)kova_password_kdf_verify(in, n, key, salt, m, t, p, out));
        out[below(32)] ^= 1;
        give_u64((uint64_t)kova_password_kdf_verify(in, n, key, salt, m, t, p, out));
    }
    end();
    begin("equal");
    for (size_t i = 0; i < 400; i++) {
        const size_t n = length(i);
        fill(in, n);
        memcpy(out, in, n);
        if (n != 0 && i % 2 == 0) out[below(n)] ^= 0x10;
        give_u64((uint64_t)kova_crypto_equal(in, out, n));
        kova_crypto_wipe(out, n);
        give(out, n);
    }
    end();
}

// ── The runtime: numbers as text, and text ──────────────────────────────────────────────────
static const char *const site = "the test";
#define NOTHING ((kova_string){(const uint8_t *)"", 0, 0}) // A text that nothing owns, to add to.

static uint64_t word(size_t i) {
    static const uint64_t WORDS[] = {0, 1, 9, 10, 99, 100, INT32_MAX, UINT64_C(1) << 31, UINT32_MAX, UINT64_C(1) << 32,
                                     9999999999, 10000000000, INT64_MAX, UINT64_C(1) << 63, UINT64_MAX, UINT64_MAX - 1};
    if (i < sizeof WORDS / sizeof *WORDS) return WORDS[i];
    const uint64_t v = next();
    return v >> below(64);
}

static void give_string(kova_string *s) {
    give(s->ptr, s->len);
    kova_drop_string(s);
    *s = NOTHING;
}

static void test_format(void) {
    kova_string s = NOTHING;
    begin("fmt_int");
    for (size_t i = 0; i < 5000; i++) {
        const uint64_t v = word(i);
        kova_native_fmt_u64(&s, v);
        kova_native_text_put(&s, " ", 1);
        kova_native_fmt_i64(&s, (int64_t)v);
        kova_native_text_put(&s, " ", 1);
        for (int how = 0; how < 4; how++) kova_native_fmt_radix(&s, v, (unsigned[]){2, 8, 16}[i % 3], how);
        kova_native_fmt_word_exp(&s, v, i % 2 == 0, i % 7 == 0 ? -1 : (int)below(30), i % 3 == 0);
        give_string(&s);
    }
    end();
    begin("fmt_float");
    for (size_t i = 0; i < 20000; i++) {
        const double v = number(i);
        kova_native_fmt_f64(&s, v);
        kova_native_text_put(&s, " ", 1);
        kova_native_fmt_float(&s, (double)(float)v, true, i % 2 == 0);
        kova_native_text_put(&s, " ", 1);
        kova_native_fmt_fixed(&s, v, (int)below(i % 50 == 0 ? 101 : 20));
        kova_native_text_put(&s, " ", 1);
        kova_native_fmt_exp(&s, i % 2 == 0 ? v : (double)(float)v, i % 2 != 0, i % 7 == 0 ? -1 : (int)below(i % 50 == 1 ? 101 : 20), i % 3 == 0);
        give_string(&s);
    }
    end();
    begin("pad");
    for (size_t i = 0; i < 2000; i++) {
        kova_native_text_put(&s, "->", 2);
        kova_native_fmt_i64(&s, (int64_t)word(i));
        if (i % 2 == 0) kova_native_plus(&s, 2);
        if (i % 3 == 0) kova_native_pad_zeros(&s, 2, below(40), i % 2 == 0 ? 1 : 0);
        else kova_native_pad(&s, 2, below(40), (int)(i % 3), i % 5 == 0 ? "é" : "*", i % 5 == 0 ? 2 : 1);
        give_string(&s);
    }
    end();
    begin("parse_float");
    for (size_t i = 0; i < 20000; i++) {
        const double v = number(i);
        kova_native_fmt_exp(&s, v, false, i % 3 == 0 ? -1 : (int)below(i % 3 == 1 ? 18 : 60), false);
        give_f64(kova_native_parse_f64(&s));
        kova_drop_string(&s);
        s = NOTHING;
        // Digits at random, with a point, whose exponent may be past every float's.
        const size_t n = 1 + below(i % 10 == 0 ? 900 : 25), point = below(n + 1);
        for (size_t k = 0; k < n; k++) {
            if (k == point && k != 0) kova_native_text_put(&s, ".", 1);
            kova_native_text_put(&s, &"0123456789"[below(10)], 1);
        }
        kova_native_text_put(&s, "e", 1);
        kova_native_fmt_i64(&s, i % 100 == 0 ? (int64_t)word(i) : (int64_t)below(700) - 350);
        give_f64(kova_native_parse_f64(&s));
        kova_drop_string(&s);
        s = NOTHING;
    }
    end();
}

static void test_text(void) {
    static const char *const PIECES[] = {"a", "Z", " ", "\n", "é", "e\u0301", "漢", "字", "👍", "👍🏽", "👩‍👩‍👧", "🇩🇪", "🇫", "\u200d", "한", "\r\n",
                                         "\xff", "\xc3", "\xed\xa0\x80", "\xf4\x90\x80\x80", "the "};
    begin("text");
    for (size_t i = 0; i < 3000; i++) {
        size_t n = 0;
        for (size_t k = below(i % 10 == 0 ? 300 : 20); k > 0; k--) {
            const char *piece = PIECES[below(sizeof PIECES / sizeof *PIECES)];
            memcpy(in + n, piece, strlen(piece));
            n += strlen(piece);
        }
        const struct kova_native_bytes text = {in, n};
        give_u64(kova_os_utf8_count(in, n, site));
        give_u64(kova_os_utf8_first_invalid(in, n, site));
        for (size_t at = 0; at < n;) {
            size_t size;
            give_u64(kova_os_utf8_decode(in + at, n - at, &size, site));
            give_u64(at = kova_os_grapheme_end(&text, at, site));
        }
        size_t stop;
        give_u64(kova_os_column_prefix(&text, i % 5 == 0 ? SIZE_MAX : below(40), &stop, site));
        give_u64(stop);
        give_u64(kova_os_hash_bytes(in, n));
        const uint8_t b = (uint8_t)"aZ\n\xc3"[below(4)];
        give_u64(kova_os_find_byte(in, n, b, site));
        give_u64(kova_os_find_control(in, n, b, ' ', site));
        const size_t from = below(n + 1), part = 1 + below(12);
        if (from + part <= n) {
            give_u64(kova_os_find(in, n, in + from, part, site));
            give_u64(kova_os_find_last(in, n, in + from, part, site));
        }
    }
    end();
}

// The search for one to three bytes, for one word and for several (`std::regex`'s `skip_info`).
static void test_regex(void) {
    begin("regex_skip");
    for (size_t i = 0; i < 3000; i++) {
        const size_t n = below(400);
        for (size_t k = 0; k < n; k++) in[k] = (uint8_t)"abcdefgh"[below(8)];
        uint64_t block[KOVA_TEDDY_WORDS + 8] = {0};
        uint32_t info = KOVA_SKIP_BYTES | (uint32_t)(i % 4) << 24 | (uint32_t)"abc"[below(3)] * 0x010101u;
        if (i % 3 == 1) {
            info |= 0x08000000u;
            block[KOVA_PREFILTER_TEXT] = 1 + below(4);
            memcpy(block + KOVA_PREFILTER_TEXT + 1, "abca", 4);
        } else if (i % 3 == 2) {
            static const uint8_t WORDS[] = {3, 'a', 'b', 'c', 4, 'h', 'e', 'a', 'd', 3, 'g', 'a', 'b'};
            const struct kova_native_bytes literals = {WORDS, sizeof WORDS};
            info |= 0x10000000u;
            give_u64(kova_os_teddy_build(&literals, block, site));
        }
        size_t skips[KOVA_SKIP_BLOCK + 1] = {0};
        const uint64_t *at_block = block;
        memcpy(&skips[KOVA_SKIP_BLOCK], &at_block, sizeof at_block);
        for (size_t at = 0; at < n; at++) give_u64(at = kova_os_regex_skip(in, n, info, at, skips, site));
        memset(skips, 0, KOVA_SKIP_BLOCK * sizeof *skips);
        for (size_t at = n; at > 0; at--) {
            give_u64(at = kova_os_regex_skip_back(in, n, info & ~0x18000000u, at, skips, site));
            if (at == 0) break;
        }
    }
    end();
}

#ifdef __wasm__
__attribute__((export_name("main")))
int run(int argc, char **argv) {
#else
int main(int argc, char **argv) {
#endif
    kova_start();
    kova_start_test_hash(7);
    wanted = argc > 1 ? argv[1] : NULL;
    test_math();
    test_checksum("crc32", kova_checksum_crc32, 0xedb88320);
    test_checksum("crc32c", kova_checksum_crc32c, 0x82f63b78);
    test_sha256();
    test_sha384();
    test_sha512();
    test_sha1();
    test_md5();
    test_keyed();
    test_aead("aes128gcm", kova_crypto_aes128gcm_expand, kova_crypto_aes128gcm_seal, kova_crypto_aes128gcm_open);
    test_aead("aes256gcm", kova_crypto_aes256gcm_expand, kova_crypto_aes256gcm_seal, kova_crypto_aes256gcm_open);
    test_aead("chacha20poly1305", NULL, kova_crypto_chacha20poly1305_seal, kova_crypto_chacha20poly1305_open);
    test_curves();
    test_mlkem();
    test_rsa();
    test_password();
    test_format();
    test_text();
    test_regex();
    return 0;
}
