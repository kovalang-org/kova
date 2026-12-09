// The map benchmark in C: N random u64 keys put into a hash map, 2N lookups of which half
// miss, half of the keys removed, then every key looked up again.
//
// The map is a port of Kova's `Map` (lib/std/map.kova), specialised to u64 keys and
// values, so this program is the ceiling for the Kova one: the same algorithm and layout,
// without Kova's checks. Entries live in parallel arrays of keys and values, in the order they
// were put (a removal moves the last entry into the gap). A SwissTable of 8-slot groups over
// their positions finds them, as Go's map: a probe matches 7 bits of the hash against a
// group's 8 control bytes at once (SWAR, no SIMD), and reads a key only where they match.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define KEY_COUNT 2000000
#define NOT_FOUND SIZE_MAX

// xorshift32, the generator every program of the benchmark shares.
static uint32_t prng_state = 2463534242u;

static uint32_t next_u32(void) {
    uint32_t x = prng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return prng_state = x;
}

// A u64 from two draws, the high half first.
static uint64_t next_u64(void) {
    uint64_t high = next_u32();
    return (high << 32) | next_u32();
}

// Kova's hash of an integer: SplitMix64's finalizer (`kova_hash_u64` in the compiler's prelude).
static uint64_t hash_u64(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

static void *xrealloc(void *p, size_t size) {
    p = realloc(p, size);
    if (!p) {
        perror("realloc");
        exit(1);
    }
    return p;
}

typedef struct {
    // The entries: `count` of `capacity`, each at one position in both arrays.
    uint64_t *keys;
    uint64_t *values;
    size_t count;
    size_t capacity;
    // The table: `ngroups` groups (0 or a power of two) of 8 slots; a control word per group,
    // a byte per slot (EMPTY, DELETED, or the top 7 bits of its key's hash), and the position
    // of the entry each slot holds.
    uint64_t *control;
    uint32_t *slots;
    size_t ngroups;
    size_t room; // empty slots that may still be filled: at most 7 in 8 are full or removed
} Map;

#define EMPTY 0xFFu
#define DELETED 0x80u
#define BYTES(b) ((uint64_t)(b) * 0x0101010101010101ULL)
#define HIGH BYTES(0x80)

// The bytes of control word `c` that are `tag`, as their high bits (hashbrown's generic
// group: a false match is a full slot beside a true one, which the key comparison drops).
static uint64_t matching(uint64_t c, uint64_t tag) {
    uint64_t x = c ^ BYTES(tag);
    return (x - BYTES(0x01)) & ~x & HIGH;
}

static uint64_t empty_bytes(uint64_t c) {
    return c & (c << 1) & HIGH;
}

// The byte of the lowest high bit set in `bits`, by a multiply as Kova finds it.
static size_t lowest(uint64_t bits) {
    return (size_t)((((bits & (0 - bits)) >> 7) * 0x0001020304050607ULL) >> 56);
}

static void mark(Map *m, size_t s, uint64_t byte) {
    unsigned shift = (s & 7) * 8;
    m->control[s >> 3] = (m->control[s >> 3] & ~(0xFFULL << shift)) | (byte << shift);
}

// The first empty or removed slot on the probe of hash `h`: whole groups, the first chosen by
// the hash's low bits, each next one a step further than the last.
static size_t free_slot(const Map *m, uint64_t h) {
    size_t mask = m->ngroups - 1, g = h & mask;
    for (size_t step = 1;; step++) {
        uint64_t found = m->control[g] & HIGH;
        if (found) {
            return (g << 3) | lowest(found);
        }
        g = (g + step) & mask;
    }
}

static void fill(Map *m, size_t s, uint64_t h, size_t e) {
    mark(m, s, h >> 57);
    m->slots[s] = (uint32_t)e;
}

// Makes a table of `ngroups` groups for the entries, which drops the removed ones.
static void rebuild(Map *m, size_t ngroups) {
    free(m->control);
    free(m->slots);
    m->control = malloc(ngroups * sizeof *m->control);
    m->slots = malloc(ngroups * 8 * sizeof *m->slots);
    if (!m->control || !m->slots) {
        perror("malloc");
        exit(1);
    }
    m->ngroups = ngroups;
    for (size_t g = 0; g < ngroups; g++) {
        m->control[g] = BYTES(EMPTY);
    }
    m->room = ngroups * 7 - m->count;
    for (size_t e = 0; e < m->count; e++) {
        uint64_t h = hash_u64(m->keys[e]);
        fill(m, free_slot(m, h), h, e);
    }
}

// The slot that holds the entry of `key`, whose hash is `h`, or NOT_FOUND.
static size_t slot_of(const Map *m, uint64_t key, uint64_t h) {
    if (m->ngroups == 0) {
        return NOT_FOUND;
    }
    size_t mask = m->ngroups - 1, g = h & mask;
    for (size_t step = 1;; step++) {
        uint64_t c = m->control[g];
        for (uint64_t found = matching(c, h >> 57); found; found &= found - 1) {
            size_t s = (g << 3) | lowest(found);
            if (m->keys[m->slots[s]] == key) {
                return s;
            }
        }
        if (empty_bytes(c)) {
            return NOT_FOUND;
        }
        g = (g + step) & mask;
    }
}

// The value of `key` in `*value`; false when it has none.
static bool map_get(const Map *m, uint64_t key, uint64_t *value) {
    size_t s = slot_of(m, key, hash_u64(key));
    if (s == NOT_FOUND) {
        return false;
    }
    *value = m->values[m->slots[s]];
    return true;
}

// Gives `key` the value `value`, a new entry when the key has none. A full table grows to
// twice its size, or is rebuilt at its size when removed entries hold half of it.
static void map_put(Map *m, uint64_t key, uint64_t value) {
    uint64_t h = hash_u64(key);
    size_t s = slot_of(m, key, h);
    if (s != NOT_FOUND) {
        m->values[m->slots[s]] = value;
        return;
    }
    if (m->count == m->capacity) {
        // As Kova's `List`: the room doubles, from at least 4.
        m->capacity = m->capacity == 0 ? 4 : m->capacity * 2;
        m->keys = xrealloc(m->keys, m->capacity * sizeof *m->keys);
        m->values = xrealloc(m->values, m->capacity * sizeof *m->values);
    }
    size_t e = m->count++;
    m->keys[e] = key;
    m->values[e] = value;
    if (m->ngroups == 0) {
        rebuild(m, 1);
        return;
    }
    s = free_slot(m, h);
    bool empty = ((m->control[s >> 3] >> ((s & 7) * 8)) & 0xFF) == EMPTY;
    if (empty && m->room == 0) {
        rebuild(m, m->count * 2 <= m->ngroups * 7 ? m->ngroups : m->ngroups * 2);
        return;
    }
    if (empty) {
        m->room--;
    }
    fill(m, s, h, e);
}

// Takes the entry of `key` out, if it has one; the last entry moves into its place, its slot
// found by its key. The slot of `key` is marked removed unless its group has an empty slot,
// where every probe reaching it ends.
static void map_remove(Map *m, uint64_t key) {
    size_t s = slot_of(m, key, hash_u64(key));
    if (s == NOT_FOUND) {
        return;
    }
    size_t e = m->slots[s];
    if (empty_bytes(m->control[s >> 3])) {
        mark(m, s, EMPTY);
        m->room++;
    } else {
        mark(m, s, DELETED);
    }
    size_t last = m->count - 1;
    if (e != last) {
        m->slots[slot_of(m, m->keys[last], hash_u64(m->keys[last]))] = (uint32_t)e;
        m->keys[e] = m->keys[last];
        m->values[e] = m->values[last];
    }
    m->count--;
}

static void map_free(Map *m) {
    free(m->keys);
    free(m->values);
    free(m->control);
    free(m->slots);
}

// What the lookups found: how many hit, and the sum of their values.
typedef struct {
    uint64_t hits;
    uint64_t found;
} Tally;

static void look_up(Tally *t, const Map *m, uint64_t key) {
    uint64_t value;
    if (map_get(m, key, &value)) {
        t->hits++;
        t->found += value;
    }
}

int main(void) {
    uint64_t *keys = malloc(KEY_COUNT * sizeof *keys);
    if (!keys) {
        perror("malloc");
        return 1;
    }
    // Each key's value is its top 24 bits, so the sum of the values found stays exact in JS.
    Map m = {0};
    for (size_t i = 0; i < KEY_COUNT; i++) {
        keys[i] = next_u64();
        map_put(&m, keys[i], keys[i] >> 40);
    }

    // Every key, each followed by a fresh random one, which is almost surely not in the map.
    Tally tally = {0};
    for (size_t i = 0; i < KEY_COUNT; i++) {
        look_up(&tally, &m, keys[i]);
        look_up(&tally, &m, next_u64());
    }

    // The keys at even positions go, and every key is looked for again.
    for (size_t i = 0; i < KEY_COUNT; i += 2) {
        map_remove(&m, keys[i]);
    }
    for (size_t i = 0; i < KEY_COUNT; i++) {
        look_up(&tally, &m, keys[i]);
    }

    printf("%llu\n", (unsigned long long)(tally.hits + tally.found + m.count));
    map_free(&m);
    free(keys);
    return 0;
}
