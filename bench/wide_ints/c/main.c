#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define PI_DIGITS 5000
#define ITEMS 100000000
#define SEED UINT64_C(88172645463325252)

#ifdef INTX
#include <intx/intx.hpp>
typedef uint64_t Word;
typedef intx::uint128 Wide;
#elif defined(SPLIT_LIMBS)
// Diagnostic: use 32-bit limbs and split the hash product into partial products.
typedef uint32_t Word;
typedef uint64_t Wide;
#else
typedef uint64_t Word;
typedef unsigned __int128 Wide;
#endif

enum { WORD_BITS = 8 * sizeof(Word) };

// Three little-endian bigints interleaved by limb.
typedef struct { Word n, q, t; } Limb;
typedef struct { Limb *data; size_t len, cap; } Limbs;

static void push(Limbs *xs, Limb x) {
    if (xs->len == xs->cap) {
        xs->cap = xs->cap ? 2 * xs->cap : 8;
        Limb *data = (Limb *)realloc(xs->data, xs->cap * sizeof(*data));
        if (!data) abort();
        xs->data = data;
    }
    xs->data[xs->len++] = x;
}

static void refine(Limbs *xs, uint16_t k) {
    Wide factor = 2u * k + 1;
    uint16_t extra = k - 1;
    Wide nc = 0, qc = 0, tc = 0;
    for (size_t i = 0; i < xs->len; ++i) {
        Limb *x = &xs->data[i];
        Wide n = (Wide)x->n * factor + (Wide)x->q * extra + nc;
        Wide q = (Wide)x->q * k + qc;
        Wide t = (Wide)x->t * factor + tc;
        *x = (Limb){(Word)n, (Word)q, (Word)t};
        nc = n >> WORD_BITS;
        qc = q >> WORD_BITS;
        tc = t >> WORD_BITS;
    }
    if (nc | qc | tc) push(xs, (Limb){(Word)nc, (Word)qc, (Word)tc});
}

static bool at_least(const Limbs *xs, bool with_q, uint64_t factor) {
    Wide lc = 0, rc = 0;
    bool ge = true;
    for (size_t i = 0; i < xs->len; ++i) {
        Limb x = xs->data[i];
        Wide lhs = (Wide)x.n + lc + (with_q ? x.q : 0);
        Wide rhs = (Wide)x.t * factor + rc;
        Word l = (Word)lhs, r = (Word)rhs;
        if (l != r) ge = l > r;
        lc = lhs >> WORD_BITS;
        rc = rhs >> WORD_BITS;
    }
    return lc == rc ? ge : lc > rc;
}

static int extract(const Limbs *xs) {
    size_t i = xs->len - 1;
    Limb hi = xs->data[i];
    uint64_t n = hi.n >> 4, q = hi.q >> 4, t = hi.t >> 4;
    if (hi.t < 65536) {
        n = hi.n; q = hi.q; t = hi.t;
        if (i != 0) {
            Limb next = xs->data[i - 1];
            n = (n << 32) | (next.n >> (WORD_BITS - 32));
            q = (q << 32) | (next.q >> (WORD_BITS - 32));
            t = (t << 32) | (next.t >> (WORD_BITS - 32));
        }
    }
    // Omitted fractions are in [0, 1) at the common place value.
    uint64_t d = n / t;
    if (n >= d * (t + 1) && n + q + 2 <= (d + 1) * t) return (int)d;
    if (n + 1 <= (d + 1) * t && n + q >= (d + 1) * (t + 1)) return -1;
    while (!at_least(xs, false, d)) --d;
    return at_least(xs, true, d + 1) ? -1 : (int)d;
}

static void emit(Limbs *xs, uint8_t digit) {
    Wide borrow = 0, nc = 0, qc = 0;
    for (size_t i = 0; i < xs->len; ++i) {
        Limb *x = &xs->data[i];
        Wide p = (Wide)x->t * digit + borrow;
        Word sub = (Word)p;
        Wide n = (Wide)(Word)(x->n - sub) * 10 + nc;
        Wide q = (Wide)x->q * 10 + qc;
        borrow = (p >> WORD_BITS) + (x->n < sub);
        x->n = (Word)n;
        x->q = (Word)q;
        nc = n >> WORD_BITS;
        qc = q >> WORD_BITS;
    }
    if (nc | qc) push(xs, (Limb){(Word)nc, (Word)qc, 0});
}

static uint64_t pidigits(void) {
    Limbs xs = {0};
    push(&xs, (Limb){3, 1, 1});
    uint16_t k = 0;
    uint64_t digest = UINT64_C(14695981039346656037);
    for (size_t i = 0; i < PI_DIGITS; ++i) {
        int digit;
        while ((digit = extract(&xs)) < 0) refine(&xs, ++k);
        digest = (digest ^ (uint64_t)digit) * UINT64_C(1099511628211);
        emit(&xs, (uint8_t)digit);
    }
    free(xs.data);
    return digest;
}

static uint64_t mul_fold(uint64_t a, uint64_t b) {
#ifdef SPLIT_LIMBS
    uint64_t a0 = (uint32_t)a, a1 = (uint32_t)(a >> 32);
    uint64_t b0 = (uint32_t)b, b1 = (uint32_t)(b >> 32);
    uint64_t p = a0 * b0;
    uint64_t upper_cross = a1 * b0 + (p >> 32);
    uint64_t lower_cross = a0 * b1 + (uint32_t)upper_cross;
    uint64_t hi = a1 * b1 + (upper_cross >> 32) + (lower_cross >> 32);
    uint64_t lo = a * b;
    return hi ^ lo;
#else
    Wide product = (Wide)a * b;
    return (uint64_t)product ^ (uint64_t)(product >> 64);
#endif
}

static uint64_t mulhash(uint64_t *input) {
    uint64_t x = SEED, hash = UINT64_C(0xa0761d6478bd642f);
    for (size_t i = 0; i < ITEMS; ++i) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        hash = mul_fold(hash ^ UINT64_C(0xe7037ed1a0b428db), x);
    }
    *input = x;
    return hash;
}

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) abort();
    return (uint64_t)ts.tv_sec * 1000000000 + (uint64_t)ts.tv_nsec;
}

int main(int argc, char **argv) {
    uint64_t start = now_ns();
    if (argc == 2 && strcmp(argv[1], "pidigits") == 0) {
        uint64_t digit_digest = pidigits();
        printf("%" PRIu64 " %" PRIu64 "\n", digit_digest, now_ns() - start);
    } else if (argc == 2 && strcmp(argv[1], "mulhash") == 0) {
        uint64_t input;
        uint64_t hash = mulhash(&input);
        printf("%" PRIu64 " %" PRIu64 " %" PRIu64 "\n", input, hash, now_ns() - start);
    } else {
        fputs("usage: wide_ints pidigits|mulhash\n", stderr);
        return 2;
    }
    return 0;
}
