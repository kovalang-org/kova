// Teddy, the search for a set of literals that Rust's `aho-corasick` and Hyperscan use, under
// `os::teddy_build` and `os::regex_skip` (`core.h`), so under a regex whose matches all start
// with one of a few literals (`std::regex`'s prefilter). Each of up to 64 literals of 1 to 4
// bytes goes in one of 8 buckets; its first `m` bytes (1 to 3, as many as the shortest has),
// its fingerprint, set its bucket's bit in two tables per byte, one by the byte's low 4 bits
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

// A Teddy search, made by `kova_teddy_build`.
struct kova_teddy {
    // The scan's 6 rows of 32 bytes (`arch/<processor>/teddy.h`).
    uint8_t masks[6 * 32];
    // The literals in each bucket, a bit each.
    uint64_t bucket[8];
    // Each literal's bytes, byte `k` in bits `8k` up, and its length.
    uint32_t value[KOVA_TEDDY_LITERALS];
    uint8_t len[KOVA_TEDDY_LITERALS];
    // The fingerprint's bytes, and the literals.
    uint8_t m, count;
};
// `std::regex` gives `os::teddy_build` a table of 80 words.
_Static_assert(sizeof(struct kova_teddy) <= 80 * 8, "a Teddy search fits std::regex's table");

// The up to 4 bytes from `p` of the `count` at `items`, byte `k` in bits `8k` up, 0 past the end.
static inline __attribute__((unused)) uint32_t kova_teddy_word(const uint8_t *items, size_t count, size_t p) {
    uint32_t w = 0;
    if (count - p >= 4) {
        memcpy(&w, items + p, 4);
    } else {
        for (size_t k = 0; p + k < count; k++) w |= (uint32_t)items[p + k] << (8 * k);
    }
    return w;
}

// Whether a literal of a bucket in `buckets` starts at `p`, whole within `count`.
static inline __attribute__((unused)) int kova_teddy_verify(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t p, unsigned buckets) {
    const uint32_t w = kova_teddy_word(items, count, p);
    const size_t left = count - p;
    for (; buckets != 0; buckets &= buckets - 1) {
        for (uint64_t lits = t->bucket[__builtin_ctz(buckets)]; lits != 0; lits &= lits - 1) {
            const unsigned l = (unsigned)__builtin_ctzll(lits);
            const size_t n = t->len[l];
            const uint32_t mask = n >= 4 ? 0xFFFFFFFFu : ((uint32_t)1 << (8 * n)) - 1;
            if (n <= left && (w & mask) == t->value[l]) return 1;
        }
    }
    return 0;
}

// The first of the 32 places from `i` whose buckets `out` holds where a literal starts, whole
// within `count`, or `SIZE_MAX`.
static inline __attribute__((unused)) size_t kova_teddy_block(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t i, const uint8_t out[32]) {
    for (size_t w = 0; w < 32; w += 8) {
        uint64_t x;
        memcpy(&x, out + w, 8);
        while (x != 0) {
            const size_t j = w + ((size_t)__builtin_ctzll(x) >> 3);
            if (i + j < count && kova_teddy_verify(t, items, count, i + j, out[j])) return i + j;
            x &= ~((uint64_t)0xFF << (8 * (j - w)));
        }
    }
    return SIZE_MAX;
}

// Where the first of `t`'s literals starts in the `count` bytes at `items`, at `from` or after
// and whole within them, or `count` when none does. `from` is at most `count`. The places too
// near the end for the scan's loads are scanned in a copy of the rest padded with zeros, each
// candidate then compared with the range itself.
static inline __attribute__((unused)) size_t kova_teddy_find(const struct kova_teddy *t, const uint8_t *items, size_t count, size_t from) {
    const size_t m = t->m;
    size_t i = from, found;
    uint8_t out[32];
    for (;;) {
        i = kova_teddy_scan(t->masks, m, items, i, count, out);
        if (i + 31 + m > count) break;
        if ((found = kova_teddy_block(t, items, count, i, out)) != SIZE_MAX) return found;
        i += 32;
    }
    if (i + m <= count) {
        uint8_t rest[64];
        memset(rest, 0, sizeof rest);
        memcpy(rest, items + i, count - i);
        if (kova_teddy_scan(t->masks, m, rest, 0, 31 + m, out) == 0 &&
            (found = kova_teddy_block(t, items, count, i, out)) != SIZE_MAX)
            return found;
    }
    return count;
}

// Makes in `table`, `size` bytes aligned as a `struct kova_teddy`, the search for the literals
// in the `bytes` bytes at `lits`, each its length (1 to 4) then its bytes. 0 where it can't:
// no literal, more than 64 or a length out of range, a table too small or out of line, or a
// processor without the scan's instructions.
static inline __attribute__((unused)) int kova_teddy_build(const uint8_t *lits, size_t bytes, uint8_t *table, size_t size) {
    if (size < sizeof(struct kova_teddy) || (uintptr_t)table % _Alignof(struct kova_teddy) != 0 || !kova_teddy_runs()) return 0;
    struct kova_teddy *t = (struct kova_teddy *)(void *)table;
    memset(t, 0, sizeof *t);
    size_t n = 0, m = 3;
    for (size_t at = 0; at < bytes;) {
        const size_t len = lits[at];
        if (len == 0 || len > 4 || len > bytes - at - 1 || n == KOVA_TEDDY_LITERALS) return 0;
        uint32_t v = 0;
        memcpy(&v, lits + at + 1, len);
        t->value[n] = v;
        t->len[n] = (uint8_t)len;
        if (len < m) m = len;
        n++;
        at += 1 + len;
    }
    if (n == 0) return 0;
    t->m = (uint8_t)m;
    t->count = (uint8_t)n;
    // A bucket per fingerprint by its low 4 bits, given out in turn.
    const uint32_t low = m == 1 ? 0x0Fu : m == 2 ? 0x0F0Fu : 0x0F0F0Fu;
    uint8_t of[KOVA_TEDDY_LITERALS];
    unsigned next = 0;
    for (size_t l = 0; l < n; l++) {
        size_t same = 0;
        while (same < l && (t->value[same] & low) != (t->value[l] & low)) same++;
        of[l] = same < l ? of[same] : (uint8_t)(next++ % 8);
        const unsigned bit = 1u << of[l];
        t->bucket[of[l]] |= (uint64_t)1 << l;
        for (size_t k = 0; k < m; k++) {
            const uint8_t b = (uint8_t)(t->value[l] >> (8 * k));
            t->masks[64 * k + (b & 15)] |= (uint8_t)bit;
            t->masks[64 * k + 32 + (b >> 4)] |= (uint8_t)bit;
        }
    }
    for (size_t r = 0; r < 6; r++) memcpy(t->masks + 32 * r + 16, t->masks + 32 * r, 16);
    return 1;
}
