// Teddy, the search for a set of literals that Rust's `aho-corasick` and Hyperscan use, under
// `os::teddy_build` and `os::regex_skip` (`core.h`), so under a regex whose matches all start
// with one of a few literals (`std::regex`'s prefilter). Each of up to 64 literals of 1 to 8
// bytes goes in one of 8 buckets; its first 1 to 4 bytes, its fingerprint (`kova_teddy_build`
// says how many), set its bucket's bit in two tables per byte, one by the byte's low 4 bits
// and one by its high 4. The scan (`arch/<processor>/teddy.h`) looks up both halves of each
// byte of 32 places at a time and keeps the buckets that every byte of the fingerprint has in
// common at a place, a few instructions for 32 places; a place with a bucket left is compared
// with that bucket's literals whole. Literals whose fingerprints have the same low 4 bits share
// a bucket, so a literal's case variants (`S` and `s`, `0x53` and `0x73`) add no false
// candidates to each other. Every load is of bytes in the range. Little-endian, as both
// processors are.
//
// Slim Teddy alone (Rust's also has Fat Teddy, 16 buckets for more literals): a set of more
// than 64 literals gets no search here. Needs `kova_teddy_scan` and `kova_teddy_runs`
// (`arch/<processor>/teddy.h`) before it; `teddy_test.c` compiles them alone.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "Teddy reads a literal's bytes as a little-endian word"
#endif

#define KOVA_TEDDY_LITERALS 64
// The words of the table `os::teddy_build` makes a search in (`std::regex`'s is as long).
#define KOVA_TEDDY_WORDS 113

// A Teddy search, made by `kova_teddy_build`.
struct kova_teddy {
    // The scan's 8 rows of 32 bytes (`arch/<processor>/teddy.h`).
    uint8_t masks[8 * 32];
    // The literals in each bucket, a bit each.
    uint64_t bucket[8];
    // Each literal's bytes, byte `k` in bits `8k` up, and its length, with `KOVA_TEDDY_CASES`
    // where it stands for each of its ASCII case variants (`kova_teddy_build`).
    uint64_t value[KOVA_TEDDY_LITERALS];
    uint8_t len[KOVA_TEDDY_LITERALS];
    // The fingerprint's bytes, and the literals.
    uint8_t m, count;
};
_Static_assert(sizeof(struct kova_teddy) <= KOVA_TEDDY_WORDS * 8, "a Teddy search fits std::regex's table");
#define KOVA_TEDDY_CASES 0x80u

// 0x20 in each byte of `v` that is an ASCII letter, either case: the bit that tells the cases
// apart. A byte's 7 low bits with 0x20 set are a lower-case letter where they are 0x61 to 0x7a;
// an add of 0x1f, and of 0x05, carries into the byte's top bit from 0x61, and from 0x7b.
static inline __attribute__((always_inline, unused)) uint64_t kova_teddy_cased(uint64_t v) {
    const uint64_t ones = 0x0101010101010101u, x = (v | 0x20 * ones) & 0x7F * ones;
    return ((x + 0x1F * ones) & ~(x + 0x05 * ones) & ~v & 0x80 * ones) >> 2;
}

// The up to 8 bytes from `p` of the `count` at `items`, byte `k` in bits `8k` up, 0 past the end.
static inline __attribute__((always_inline, unused)) uint64_t kova_teddy_word(const uint8_t *items, size_t count, size_t p) {
    uint64_t w = 0;
    if (count - p >= 8) {
        memcpy(&w, items + p, 8);
    } else {
        for (size_t k = 0; p + k < count; k++) w |= (uint64_t)items[p + k] << (8 * k);
    }
    return w;
}

// Whether a literal of a bucket in `buckets` starts at `p`, whole within `count`.
static inline __attribute__((always_inline, unused)) int kova_teddy_verify(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t p, unsigned buckets) {
    const uint64_t w = kova_teddy_word(items, count, p);
    const size_t left = count - p;
    for (; buckets != 0; buckets &= buckets - 1) {
        for (uint64_t lits = t->bucket[__builtin_ctz(buckets)]; lits != 0; lits &= lits - 1) {
            const unsigned l = (unsigned)__builtin_ctzll(lits);
            const size_t n = t->len[l] & 15;
            const uint64_t mask = n >= 8 ? ~(uint64_t)0 : ((uint64_t)1 << (8 * n)) - 1;
            const uint64_t cases = t->len[l] & KOVA_TEDDY_CASES ? kova_teddy_cased(t->value[l]) : 0;
            if (n <= left && ((w | cases) & mask) == t->value[l]) return 1;
        }
    }
    return 0;
}

// The first of the places `i + j`, for each bit `j` of `places`, where a literal of the buckets
// `out[j]` starts, whole within `count`, or `SIZE_MAX`. Inside each scan's loop, whose
// registers it leaves alone.
static inline __attribute__((always_inline, unused)) size_t kova_teddy_block(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t i, uint32_t places, const uint8_t out[32]) {
    for (; places != 0; places &= places - 1) {
        const size_t j = (size_t)__builtin_ctz(places);
        if (i + j < count && kova_teddy_verify(t, items, count, i + j, out[j])) return i + j;
    }
    return SIZE_MAX;
}

// Where the first of `t`'s literals starts in the `count` bytes at `items`, at `from` or after
// and whole within them, or `count` when none does. `from` is at most `count`. The places too
// near the end for the scan's loads are scanned in a copy of the rest padded with zeros, each
// candidate then compared with the copy as far as the range goes.
static inline __attribute__((unused)) size_t kova_teddy_find(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t from) {
    const size_t m = t->m;
    size_t i = from, found;
    if ((found = kova_teddy_scan(t, t->masks, m, items, &i, count, count)) != SIZE_MAX) return found;
    if (i + m <= count) {
        uint8_t rest[64];
        memset(rest, 0, sizeof rest);
        memcpy(rest, items + i, count - i);
        size_t at = 0;
        if ((found = kova_teddy_scan(t, t->masks, m, rest, &at, 31 + m, count - i)) != SIZE_MAX) return i + found;
    }
    return count;
}

// Makes in `table`, `size` bytes aligned as a `struct kova_teddy`, the search for the literals
// in the `bytes` bytes at `lits`, each its length (1 to 8) then its bytes. 0 where it can't:
// no literal, more than 64 or a length out of range, a table too small or out of line, or a
// processor without the scan's instructions.
//
// A case-blind pattern's literals are mostly the case variants of a few: `(?i)sherlock`'s are
// the 32 of `sherl`, each compared at every candidate. Literals of one length that are all the
// ASCII case variants of one (none missing) are compared as one, with each letter's case bit
// set in the text's bytes and the literal's alike.
static inline __attribute__((unused)) int kova_teddy_build(const uint8_t *lits, size_t bytes, uint8_t *table, size_t size) {
    if (size < sizeof(struct kova_teddy) || (uintptr_t)table % _Alignof(struct kova_teddy) != 0 || !kova_teddy_runs()) return 0;
    struct kova_teddy *t = (struct kova_teddy *)(void *)table;
    // The rest is written as far as it is read.
    memset(t->masks, 0, sizeof t->masks);
    memset(t->bucket, 0, sizeof t->bucket);
    uint64_t value[KOVA_TEDDY_LITERALS];
    uint8_t len_of[KOVA_TEDDY_LITERALS];
    size_t n = 0, m = 4;
    int weak = 0;
    for (size_t at = 0; at < bytes;) {
        const size_t len = lits[at];
        if (len == 0 || len > 8 || len > bytes - at - 1 || n == KOVA_TEDDY_LITERALS) return 0;
        uint64_t v = 0;
        memcpy(&v, lits + at + 1, len);
        value[n] = v;
        len_of[n] = (uint8_t)len;
        if (len < m) m = len;
        weak |= len >= 4 && (v & 0xE0u) == 0xC0u && (v >> 16 & 0xE0u) == 0xC0u;
        n++;
        at += 1 + len;
    }
    if (n == 0) return 0;
    // The fingerprint: 3 bytes, as many as the shortest literal has where fewer, and 4 where a
    // literal's first 3 are two characters of 2 bytes each and the start of the second: 3 bytes
    // of Cyrillic (`d0 a8 d0`, `Ш` then `е`'s first byte, as `d0` or `d1` starts nearly every
    // letter) test one letter, and a text then has a candidate every few dozen bytes. A 4th
    // byte costs the scan about 40% more on every text, which 3 bytes of other text (ASCII,
    // the 3 bytes of a CJK character) don't repay.
    if (m == 4 && !weak) m = 3;
    t->m = (uint8_t)m;
    // The literals compared: each literal's, but one for a whole set of case variants, and none
    // for a literal twice (`entry`: the one each literal is compared as).
    uint8_t entry[KOVA_TEDDY_LITERALS], same[KOVA_TEDDY_LITERALS];
    uint64_t folded[KOVA_TEDDY_LITERALS];
    for (size_t l = 0; l < n; l++) {
        folded[l] = value[l] | kova_teddy_cased(value[l]);
        same[l] = (uint8_t)l;
        for (size_t o = 0; o < l && same[l] == l; o++)
            if (len_of[o] == len_of[l] && value[o] == value[l]) same[l] = (uint8_t)o;
    }
    size_t count = 0;
    for (size_t l = 0; l < n; l++) {
        const uint64_t cased = kova_teddy_cased(value[l]);
        size_t variants = 0, e = 0;
        for (size_t o = 0; o < n; o++) variants += same[o] == o && len_of[o] == len_of[l] && folded[o] == folded[l];
        if (cased != 0 && variants == (size_t)1 << __builtin_popcountll(cased)) {
            while (e < count && !(t->len[e] == (len_of[l] | KOVA_TEDDY_CASES) && t->value[e] == folded[l])) e++;
            if (e == count) t->value[count] = folded[l], t->len[count++] = (uint8_t)(len_of[l] | KOVA_TEDDY_CASES);
        } else if (same[l] < l) {
            e = entry[same[l]];
        } else {
            e = count;
            t->value[count] = value[l], t->len[count++] = len_of[l];
        }
        entry[l] = (uint8_t)e;
    }
    t->count = (uint8_t)count;
    // A bucket per fingerprint by its low 4 bits, given out in turn; a literal's case variants
    // have its low 4 bits, so they share its bucket.
    const uint64_t low = 0x0F0F0F0Fu >> (8 * (4 - m));
    uint8_t of[KOVA_TEDDY_LITERALS];
    unsigned next = 0;
    for (size_t e = 0; e < count; e++) {
        size_t same = 0;
        while (same < e && (t->value[same] & low) != (t->value[e] & low)) same++;
        of[e] = same < e ? of[same] : (uint8_t)(next++ % 8);
        t->bucket[of[e]] |= (uint64_t)1 << e;
    }
    for (size_t l = 0; l < n; l++) {
        const unsigned bit = 1u << of[entry[l]];
        for (size_t k = 0; k < m; k++) {
            const uint8_t b = (uint8_t)(value[l] >> (8 * k));
            t->masks[64 * k + (b & 15)] |= (uint8_t)bit;
            t->masks[64 * k + 32 + (b >> 4)] |= (uint8_t)bit;
        }
    }
    for (size_t r = 0; r < 8; r++) memcpy(t->masks + 32 * r + 16, t->masks + 32 * r, 16);
    return 1;
}
