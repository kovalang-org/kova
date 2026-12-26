// `kova_teddy_find` (`teddy.h`, its scan in `arch/<processor>/teddy.h`) against a byte loop:
// sets of literals of each length mix, range lengths 0..70 with a literal
// at each place, its first or last byte wrong, and over either end of the range;
// ranges that end or start at a page with no access beside it; random ranges, starts and sets;
// and the sets it refuses. On x86-64 with each scan: SSSE3's, and AVX2's where the processor
// has it. `system_cc.test.kova`'s test compiles and runs it.
#define _GNU_SOURCE
#include "find_byte.h"
#include "teddy_arch.h"
#include "teddy.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static unsigned long failures;

// A set of literals as `kova_teddy_build` reads them, and the table it made.
struct set {
    const char *name;
    size_t n;
    uint8_t len[KOVA_TEDDY_LITERALS];
    uint8_t lit[KOVA_TEDDY_LITERALS][8];
    // Whether a literal starts with each byte, for the byte loop.
    uint8_t first[256];
    _Alignas(struct kova_teddy) uint8_t table[sizeof(struct kova_teddy)];
};

static int build(struct set *s) {
    memset(s->first, 0, sizeof s->first);
    for (size_t l = 0; l < s->n; l++) s->first[s->lit[l][0]] = 1;
    uint8_t packed[KOVA_TEDDY_LITERALS * 9 + 9];
    size_t bytes = 0;
    for (size_t l = 0; l < s->n; l++) {
        packed[bytes++] = s->len[l];
        memcpy(packed + bytes, s->lit[l], s->len[l]);
        bytes += s->len[l];
    }
    return kova_teddy_build(packed, bytes, s->table, sizeof s->table);
}

// A set of the literals in `text`, separated by `|`, each 1 to 8 bytes.
static void set_of(struct set *s, const char *name, const char *text) {
    s->name = name;
    s->n = 0;
    for (const char *p = text;;) {
        const char *bar = strchr(p, '|');
        const size_t len = bar == NULL ? strlen(p) : (size_t)(bar - p);
        s->len[s->n] = (uint8_t)len;
        memcpy(s->lit[s->n], p, len);
        s->n++;
        if (bar == NULL) break;
        p = bar + 1;
    }
}

static size_t reference(const struct set *s, const uint8_t *items, size_t count, size_t from) {
    for (size_t i = from; i < count; i++)
        if (s->first[items[i]])
            for (size_t l = 0; l < s->n; l++)
            if (s->len[l] <= count - i && memcmp(items + i, s->lit[l], s->len[l]) == 0) return i;
    return count;
}

static void check(const struct set *s, const uint8_t *items, size_t count, size_t from, const char *what) {
    const size_t want = reference(s, items, count, from);
    const size_t got = kova_teddy_find((const struct kova_teddy *)(const void *)s->table, items, count, from);
    if (got == want) return;
    if (failures++ < 20)
        fprintf(stderr, "%s, %s: offset %zu count %zu from %zu: got %zu, want %zu\n", s->name, what,
                (size_t)((uintptr_t)items & 63), count, from, got, want);
}

// Sets of each fingerprint length (1 to 4 bytes), literal length (1 to 8) and size, case
// variants (all of a literal's, and some missing), bytes past 0x7f, one literal the prefix of
// another, NUL bytes, and 64 literals, more than one to a bucket.
static const char *const texts[][2] = {
    {"one byte", "Q"},
    {"two bytes", "Qe"},
    {"four bytes", "Sher"},
    {"eight bytes", "Sherlock"},
    {"lengths 1 to 4", "a|bc|def|ghij"},
    {"lengths 4 to 8", "abcd|bcdef|cdefgh|defghij|efghijkl"},
    {"lengths 5 to 8, same first 4", "Holme|Holmes|Holmes'|Holmesia"},
    {"case variants", "SHER|SHEr|SHeR|SHer|ShER|ShEr|SheR|Sher|sHER|sHEr|sHeR|sHer|shER|shEr|sheR|sher"},
    {"case variants, one missing", "SH|Sh|sH|@x|`X"},
    {"case variants by non-letters 0x20 apart", "a@|A@|a`|[z|{Z"},
    {"names", "Sher|John|Iren|Insp|Prof"},
    {"Cyrillic", "\xd0\xa8\xd0\x95|\xd0\xa8\xd0\xb5|\xd1\x88\xd0\x95|\xd1\x88\xd0\xb5"},
    {"Cyrillic, 8 bytes", "\xd0\xa8\xd0\xb5\xd1\x80\xd0\xbb|\xd0\x92\xd0\xb0\xd1\x82\xd1\x81|\xd0\x9f\xd1\x80\xd0\xbe|\xd0\x98\xd1\x80\xd0\xb5\xd0\xbd"},
    {"Kelvin", "K|k|\xe2\x84\xaa"},
    {"prefixes", "ab|abc|abcd|b"},
    {"same nibbles", "aq|Aa|qa|1!"},
};

static void sets(struct set *out, size_t *count) {
    size_t n = 0;
    for (size_t i = 0; i < sizeof texts / sizeof texts[0]; i++) set_of(&out[n++], texts[i][0], texts[i][1]);
    // Literals with NUL bytes, which no byte past the range may stand for.
    struct set *z = &out[n++];
    z->name = "NUL bytes";
    z->n = 2;
    z->len[0] = 2, z->lit[0][0] = 'x', z->lit[0][1] = 0;
    z->len[1] = 3, z->lit[1][0] = 0, z->lit[1][1] = 0, z->lit[1][2] = 0;
    // 64 literals of 3 bytes over few values, so buckets hold several of them.
    struct set *s = &out[n++];
    s->name = "64 literals";
    s->n = KOVA_TEDDY_LITERALS;
    for (size_t l = 0; l < KOVA_TEDDY_LITERALS; l++) {
        s->len[l] = 3;
        s->lit[l][0] = (uint8_t)("abcd"[l % 4]);
        s->lit[l][1] = (uint8_t)("efgh"[l / 4 % 4]);
        s->lit[l][2] = (uint8_t)("ijkl"[l / 16]);
    }
    // 64 literals of 8 bytes, the case variants of 6 letters then 2 more, all in one bucket.
    struct set *c = &out[n++];
    c->name = "64 literals of 8 bytes";
    c->n = KOVA_TEDDY_LITERALS;
    for (size_t l = 0; l < KOVA_TEDDY_LITERALS; l++) {
        c->len[l] = 8;
        for (size_t k = 0; k < 8; k++) c->lit[l][k] = (uint8_t)("sherlock"[k] ^ (k < 6 && (l >> k & 1) ? 0x20 : 0));
    }
    *count = n;
}

// Each alignment of a 32-byte block and each range length 0..70, from 0 and from a place
// inside: the literals nowhere; a literal (each of a set's first, middle and last) at each
// place, and with its first or last byte wrong; and over either end of the range.
static void alignments(struct set *s) {
    static _Alignas(64) uint8_t buf[64 * 4];
    for (size_t off = 0; off < 32; off++) {
        for (size_t count = 0; count <= 70; count++) {
            uint8_t *items = buf + 64 + off;
            memset(buf, 'x', sizeof buf);
            check(s, items, count, 0, "absent");
            for (size_t l = 0; l < s->n; l += s->n < 3 ? 1 : (s->n - 1) / 2) {
                const size_t n = s->len[l];
                memcpy(items + (ptrdiff_t)count - (ptrdiff_t)n + 1, s->lit[l], n);
                check(s, items, count, 0, "over the end");
                memset(buf, 'x', sizeof buf);
                memcpy(items - 1, s->lit[l], n);
                check(s, items, count, 0, "over the start");
                memset(buf, 'x', sizeof buf);
                // Both scans load unaligned from `from`, never rounding the address, so moving
                // the buffer repeats the same lanes and tail. Cross every place with every
                // alignment at 70 (two full blocks and a tail), and every length at offset 0.
                if (off != 0 && count != 70) continue;
                for (size_t i = 0; i + n <= count; i++) {
                    memcpy(items + i, s->lit[l], n);
                    check(s, items, count, 0, "one");
                    check(s, items, count, i, "one, from it");
                    check(s, items, count, i + 1 < count ? i + 1 : count, "one, from after it");
                    items[i] ^= 0x20;
                    check(s, items, count, 0, "first byte wrong");
                    items[i] ^= 0x20;
                    items[i + n - 1] ^= 0x20;
                    check(s, items, count, 0, "last byte wrong");
                    items[i + n - 1] ^= 0x20;
                    memset(items + i, 'x', n);
                }
            }
        }
    }
}

// Ranges ending on a page's last byte with the next page unmapped, and starting on a page's
// first byte with the page before unmapped: a read past either faults.
static void pages(struct set *s) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *map = mmap(NULL, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    if (mprotect(map, page, PROT_NONE) != 0 || mprotect(map + 2 * page, page, PROT_NONE) != 0) {
        perror("mprotect");
        exit(2);
    }
    uint8_t *lo = map + page, *hi = map + 2 * page;
    for (size_t count = 0; count <= 100; count++) {
        memset(lo, 'x', page);
        check(s, hi - count, count, 0, "page end, absent");
        check(s, lo, count, 0, "page start, absent");
        for (size_t l = 0; l < s->n; l++) {
            const size_t n = s->len[l];
            if (count < n) continue;
            memset(lo, 'x', page);
            memcpy(hi - n, s->lit[l], n);
            check(s, hi - count, count, 0, "page end");
            memcpy(lo, s->lit[l], n);
            check(s, lo, count, 0, "page start");
        }
    }
    memset(lo, 'x', page);
    check(s, lo, page, 0, "whole page, absent");
    munmap(map, 3 * page);
}

// Random ranges and starts of a random buffer over a few byte values, past 0x7f among them,
// with random sets of 1 to 64 literals cut from it (found, mostly) or made of the same values.
static void random_ranges(void) {
    enum { size = 1 << 16 };
    static _Alignas(64) uint8_t buf[size];
    static const uint8_t values[] = {'a', 'A', 'q', 'Q', ' ', '1', 0xd0, 0xb5};
    static struct set s;
    s.name = "random";
    uint64_t seed = 0x9e3779b97f4a7c15u;
    for (unsigned round = 0; round < 20000; round++) {
        if (round % 1000 == 0) {
            const unsigned spread = 2u + round / 1000 % 7;
            for (size_t i = 0; i < size; i++) {
                seed = seed * 6364136223846793005u + 1442695040888963407u;
                buf[i] = values[(seed >> 33) % spread];
            }
        }
        seed = seed * 6364136223846793005u + 1442695040888963407u;
        s.n = 1 + (size_t)(seed >> 50) % (round % 4 == 0 ? KOVA_TEDDY_LITERALS : 8);
        for (size_t l = 0; l < s.n; l++) {
            seed = seed * 6364136223846793005u + 1442695040888963407u;
            s.len[l] = (uint8_t)(1 + (seed >> 20) % (round % 3 == 0 ? 4 : 8));
            if (round % 2 == 0) {
                memcpy(s.lit[l], buf + (size_t)(seed >> 30) % (size - 8), 8);
            } else {
                for (size_t k = 0; k < 8; k++) s.lit[l][k] = values[(seed >> (25 + 3 * k)) % 8];
            }
        }
        if (!build(&s)) {
            failures++;
            fprintf(stderr, "random: a set of %zu literals refused\n", s.n);
            continue;
        }
        for (unsigned j = 0; j < 8; j++) {
            seed = seed * 6364136223846793005u + 1442695040888963407u;
            const size_t count = (size_t)(seed >> 20) % (j == 0 ? 4096 : 300);
            const size_t start = (size_t)(seed >> 40) % (size - count);
            check(&s, buf + start, count, count == 0 ? 0 : (size_t)(seed >> 8) % count, "random");
        }
    }
}

// What `kova_teddy_build` refuses.
static void refused(void) {
    static struct set s;
    set_of(&s, "refused", "ab");
    s.len[0] = 0;
    if (build(&s)) failures++, fprintf(stderr, "refused: a literal of 0 bytes built\n");
    s.len[0] = 9;
    if (build(&s)) failures++, fprintf(stderr, "refused: a literal of 9 bytes built\n");
    s.n = 0;
    if (build(&s)) failures++, fprintf(stderr, "refused: no literal built\n");
    uint8_t packed[(KOVA_TEDDY_LITERALS + 1) * 2];
    for (size_t i = 0; i < sizeof packed; i += 2) packed[i] = 1, packed[i + 1] = (uint8_t)i;
    if (kova_teddy_build(packed, sizeof packed, s.table, sizeof s.table))
        failures++, fprintf(stderr, "refused: 65 literals built\n");
    if (kova_teddy_build(packed, 2, s.table, sizeof s.table - 1))
        failures++, fprintf(stderr, "refused: a table too small built\n");
    if (kova_teddy_build(packed, 2, s.table + 1, sizeof s.table - 1))
        failures++, fprintf(stderr, "refused: a table out of line built\n");
}

// Literals compared as one: all the case variants of one, and one literal twice.
static void merged(void) {
    static const struct {
        const char *text;
        unsigned count;
    } want[] = {
        {"SH|Sh|sH|sh|x", 2}, {"SH|Sh|sh", 3}, {"ab|ab|AB", 2}, {"a1|A1|b", 2}, {"\xc5\xbfh|\xc5\xbfH|sh", 2},
    };
    static struct set s;
    for (size_t i = 0; i < sizeof want / sizeof want[0]; i++) {
        set_of(&s, "merged", want[i].text);
        if (!build(&s) || ((const struct kova_teddy *)(const void *)s.table)->count != want[i].count)
            failures++, fprintf(stderr, "merged %zu: want %u literals\n", i, want[i].count);
    }
}

// The fingerprint's length: 4 bytes only where 3 test a single character of 2 bytes.
static void fingerprints(void) {
    static const struct {
        const char *text;
        unsigned m;
    } want[] = {
        {"Sherlock|John", 3}, {"ab|abcdefgh", 2}, {"\xe4\xb8\x96\xe7\x95\x8c", 3},
        {"\xd0\xa8\xd0\xb5|John", 4}, {"\xd0\xa8\xd0", 3}, {"a\xd0\xa8\xd0\xb5", 3},
    };
    static struct set s;
    for (size_t i = 0; i < sizeof want / sizeof want[0]; i++) {
        set_of(&s, "fingerprint", want[i].text);
        if (!build(&s) || ((const struct kova_teddy *)(const void *)s.table)->m != want[i].m)
            failures++, fprintf(stderr, "fingerprint of %zu: want %u bytes\n", i, want[i].m);
    }
}

static void all(void) {
    static struct set list[sizeof texts / sizeof texts[0] + 3];
    size_t n;
    sets(list, &n);
    for (size_t i = 0; i < n; i++) {
        if (!build(&list[i])) {
            failures++;
            fprintf(stderr, "%s: refused\n", list[i].name);
            continue;
        }
        alignments(&list[i]);
        pages(&list[i]);
    }
    random_ranges();
    refused();
    fingerprints();
    merged();
}

int main(void) {
#ifdef __x86_64__
    // Each scan: SSSE3's, then AVX2's where this processor has it; none without SSSE3.
    const int cpu = kova_find_cpu();
    if (!(cpu & KOVA_CPU_SSSE3)) {
        printf("teddy: no SSSE3 here, no scan run\n");
        return 0;
    }
    kova_find_cpu_state = KOVA_CPU_KNOWN | KOVA_CPU_SSSE3;
    all();
    if (cpu & KOVA_CPU_AVX2) {
        kova_find_cpu_state = KOVA_CPU_KNOWN | KOVA_CPU_SSSE3 | KOVA_CPU_AVX2;
        all();
    } else {
        printf("teddy: no AVX2 here, its scan not run\n");
    }
    kova_find_cpu_state = KOVA_CPU_KNOWN;
    static struct set s;
    set_of(&s, "no SSSE3", "ab");
    if (build(&s)) failures++, fprintf(stderr, "no SSSE3: a search built\n");
#else
    all();
#endif
    if (failures != 0) {
        fprintf(stderr, "%lu failures\n", failures);
        return 1;
    }
    printf("teddy: alignments, pages and random ranges agree\n");
    return 0;
}
