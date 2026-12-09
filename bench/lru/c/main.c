// LRU cache benchmark: the C port of bench/lru/kova, the same structure without Kova's checks.
//
// The cache is a doubly-linked list of entries in a pool, reached by generation-checked
// handles, and a map from key to handle. The pool ports std::HandleMap, the map ports Map
// (lib/std/handle_map.kova, map.kova): entries kept in insertion order in parallel arrays,
// found through a SwissTable of 8-slot groups over their positions. Both are sized once for
// the cache's capacity, as the Kova cache reserves them; the map's table is rebuilt when removed
// slots fill it, as Kova's.
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void die(const char *msg) {
    fprintf(stderr, "panic: %s\n", msg);
    abort();
}

static void *xmalloc(size_t n) {
    void *p = malloc(n);
    if (p == NULL) die("out of memory");
    return p;
}

// ---- Pool and handles ----------------------------------------------------------------

// A handle names a slot and the generation the slot had when its value was added. Live
// generations are odd, so generation 0 is never live and serves as "no handle".
typedef struct {
    uint32_t index;
    uint32_t generation;
} Handle;

static const Handle NO_HANDLE = {0, 0};

static bool handle_is_none(Handle h) { return h.generation == 0; }

typedef struct {
    uint64_t key;
    uint64_t val;
    Handle prev;
    Handle next;
} Entry;

typedef struct {
    uint32_t generation;  // odd while the slot holds a value
    uint32_t next;        // while free: the next free slot plus one, 0 for none
} Slot;

typedef struct {
    Entry *items;
    Slot *slots;
    size_t len;       // slots in use, live or free
    size_t capacity;
    uint32_t free;    // the first free slot plus one, 0 for none
    size_t count;     // live values
} Pool;

static void pool_init(Pool *p, size_t capacity) {
    p->items = xmalloc(capacity * sizeof *p->items);
    p->slots = xmalloc(capacity * sizeof *p->slots);
    p->len = 0;
    p->capacity = capacity;
    p->free = 0;
    p->count = 0;
}

static void pool_free(Pool *p) {
    free(p->items);
    free(p->slots);
}

static Handle pool_add(Pool *p, Entry e) {
    p->count++;
    if (p->free != 0) {
        uint32_t i = p->free - 1;
        p->free = p->slots[i].next;
        p->slots[i].generation++;
        p->items[i] = e;
        return (Handle){i, p->slots[i].generation};
    }
    if (p->len == p->capacity) die("the pool is full");
    uint32_t i = (uint32_t)p->len++;
    p->slots[i] = (Slot){1, 0};
    p->items[i] = e;
    return (Handle){i, 1};
}

// The entry of `h`; a stale handle panics, as in Kova.
static Entry *pool_at(Pool *p, Handle h) {
    if (h.index >= p->len) die("the handle is not of this pool");
    if (p->slots[h.index].generation != h.generation) die("the handle is stale");
    return &p->items[h.index];
}

static void pool_remove(Pool *p, Handle h) {
    pool_at(p, h);
    Slot *s = &p->slots[h.index];
    if (h.generation == UINT32_MAX) {
        s->generation = 0;  // retired: this slot's generation can't grow again
    } else {
        s->generation++;
        s->next = p->free;
        p->free = h.index + 1;
    }
    p->count--;
}

// ---- Map from u64 to Handle ----------------------------------------------------------

// SplitMix64's finalizer, Kova's hash of an integer.
static uint64_t hash_u64(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

// Entries at positions 0..len in two parallel arrays, found by a SwissTable over their
// positions, as Kova's Map: groups of 8 slots, each group a control word (a byte per slot: EMPTY,
// DELETED, or the top 7 bits of the key's hash) and each slot an entry's position. A probe
// visits whole groups, triangularly, matching the hash's 7 bits against a group's 8 control
// bytes at once (SWAR), and stops at a group with an empty slot. At most 7 slots in 8 hold an
// entry or a removed one; when removed ones fill it, the table is rebuilt from the keys, at its
// size or twice it, as Kova's.
typedef struct {
    uint64_t *keys;
    Handle *values;
    size_t len;
    size_t capacity;
    uint64_t *control; // a control word per group
    uint32_t *slots;   // the entry's position, 8 per group
    size_t ngroups;    // a power of two
    size_t room;       // empty slots that may still be filled
} Map;

#define NOT_FOUND SIZE_MAX
#define EMPTY 0xFFu
#define DELETED 0x80u
#define BYTES(b) ((uint64_t)(b) * 0x0101010101010101ULL)
#define HIGH BYTES(0x80)

static uint64_t map_matching(uint64_t c, uint64_t tag) {
    uint64_t x = c ^ BYTES(tag);
    return (x - BYTES(0x01)) & ~x & HIGH;
}

static uint64_t map_empty(uint64_t c) { return c & (c << 1) & HIGH; }

// The byte of the lowest high bit set in `bits`, by a multiply as Kova finds it.
static size_t map_lowest(uint64_t bits) {
    return (size_t)((((bits & (0 - bits)) >> 7) * 0x0001020304050607ULL) >> 56);
}

static void map_mark(Map *m, size_t s, uint64_t byte) {
    unsigned shift = (s & 7) * 8;
    m->control[s >> 3] = (m->control[s >> 3] & ~(0xFFULL << shift)) | (byte << shift);
}

// The first empty or removed slot on the probe of hash `h`.
static size_t map_free_slot(const Map *m, uint64_t h) {
    size_t mask = m->ngroups - 1, g = h & mask;
    for (size_t step = 1;; step++) {
        uint64_t found = m->control[g] & HIGH;
        if (found) return (g << 3) | map_lowest(found);
        g = (g + step) & mask;
    }
}

static void map_fill(Map *m, size_t s, uint64_t h, size_t e) {
    map_mark(m, s, h >> 57);
    m->slots[s] = (uint32_t)e;
}

// A table of `ngroups` groups for the entries held, which drops the removed ones.
static void map_rebuild(Map *m, size_t ngroups) {
    free(m->control);
    free(m->slots);
    m->control = xmalloc(ngroups * sizeof *m->control);
    m->slots = xmalloc(ngroups * 8 * sizeof *m->slots);
    m->ngroups = ngroups;
    for (size_t g = 0; g < ngroups; g++) m->control[g] = BYTES(EMPTY);
    m->room = ngroups * 7 - m->len;
    for (size_t e = 0; e < m->len; e++) {
        uint64_t h = hash_u64(m->keys[e]);
        map_fill(m, map_free_slot(m, h), h, e);
    }
}

static void map_init(Map *m, size_t capacity) {
    m->keys = xmalloc(capacity * sizeof *m->keys);
    m->values = xmalloc(capacity * sizeof *m->values);
    m->len = 0;
    m->capacity = capacity;
    m->control = NULL;
    m->slots = NULL;
    size_t ngroups = 1;
    while (ngroups * 7 < capacity) ngroups *= 2;
    map_rebuild(m, ngroups);
}

static void map_free(Map *m) {
    free(m->keys);
    free(m->values);
    free(m->control);
    free(m->slots);
}

// The slot holding `key`, whose hash is `h`, or NOT_FOUND.
static size_t map_slot_of(const Map *m, uint64_t key, uint64_t h) {
    size_t mask = m->ngroups - 1, g = h & mask;
    for (size_t step = 1;; step++) {
        uint64_t c = m->control[g];
        for (uint64_t found = map_matching(c, h >> 57); found; found &= found - 1) {
            size_t s = (g << 3) | map_lowest(found);
            if (m->keys[m->slots[s]] == key) return s;
        }
        if (map_empty(c)) return NOT_FOUND;
        g = (g + step) & mask;
    }
}

// The handle stored for `key`, or NO_HANDLE.
static Handle map_get(const Map *m, uint64_t key) {
    size_t s = map_slot_of(m, key, hash_u64(key));
    return s == NOT_FOUND ? NO_HANDLE : m->values[m->slots[s]];
}

static void map_put(Map *m, uint64_t key, Handle value) {
    uint64_t h = hash_u64(key);
    size_t s = map_slot_of(m, key, h);
    if (s != NOT_FOUND) {
        m->values[m->slots[s]] = value;
        return;
    }
    if (m->len == m->capacity) die("the map is full");
    size_t e = m->len++;
    m->keys[e] = key;
    m->values[e] = value;
    s = map_free_slot(m, h);
    bool empty = ((m->control[s >> 3] >> ((s & 7) * 8)) & 0xFF) == EMPTY;
    if (empty && m->room == 0) {
        map_rebuild(m, m->len * 2 <= m->ngroups * 7 ? m->ngroups : m->ngroups * 2);
        return;
    }
    if (empty) m->room--;
    map_fill(m, s, h, e);
}

// Removes `key`'s entry, if any; the last entry moves into its position, its slot found by
// its key. The slot of `key` is marked removed unless its group has an empty slot, where every
// probe reaching the group ends.
static void map_remove(Map *m, uint64_t key) {
    size_t s = map_slot_of(m, key, hash_u64(key));
    if (s == NOT_FOUND) return;
    size_t e = m->slots[s];
    if (map_empty(m->control[s >> 3])) {
        map_mark(m, s, EMPTY);
        m->room++;
    } else {
        map_mark(m, s, DELETED);
    }
    size_t last = m->len - 1;
    if (e != last) {
        m->slots[map_slot_of(m, m->keys[last], hash_u64(m->keys[last]))] = (uint32_t)e;
        m->keys[e] = m->keys[last];
        m->values[e] = m->values[last];
    }
    m->len--;
}

// ---- LRU cache -----------------------------------------------------------------------

typedef struct {
    Pool entries;
    Map index;
    Handle head;  // most recently used
    Handle tail;  // least recently used
    size_t cap;
} Lru;

static void lru_init(Lru *c, size_t cap) {
    pool_init(&c->entries, cap);
    map_init(&c->index, cap);
    c->head = NO_HANDLE;
    c->tail = NO_HANDLE;
    c->cap = cap;
}

static void lru_free(Lru *c) {
    pool_free(&c->entries);
    map_free(&c->index);
}

static void lru_detach(Lru *c, Handle h) {
    Entry *e = pool_at(&c->entries, h);
    if (!handle_is_none(e->prev)) pool_at(&c->entries, e->prev)->next = e->next;
    else c->head = e->next;
    if (!handle_is_none(e->next)) pool_at(&c->entries, e->next)->prev = e->prev;
    else c->tail = e->prev;
}

static void lru_push_front(Lru *c, Handle h) {
    Entry *e = pool_at(&c->entries, h);
    e->prev = NO_HANDLE;
    e->next = c->head;
    if (!handle_is_none(c->head)) pool_at(&c->entries, c->head)->prev = h;
    else c->tail = h;
    c->head = h;
}

// Looks `key` up; on a hit stores its value in *val, makes it the most recently used and
// returns true.
static bool lru_get(Lru *c, uint64_t key, uint64_t *val) {
    Handle h = map_get(&c->index, key);
    if (handle_is_none(h)) return false;
    lru_detach(c, h);
    lru_push_front(c, h);
    *val = pool_at(&c->entries, h)->val;
    return true;
}

static void lru_put(Lru *c, uint64_t key, uint64_t val) {
    Handle found = map_get(&c->index, key);
    if (!handle_is_none(found)) {
        pool_at(&c->entries, found)->val = val;
        lru_detach(c, found);
        lru_push_front(c, found);
        return;
    }
    if (c->entries.count == c->cap) {
        Handle old = c->tail;
        if (handle_is_none(old)) die("a full cache has a tail");
        lru_detach(c, old);
        map_remove(&c->index, pool_at(&c->entries, old)->key);
        pool_remove(&c->entries, old);
    }
    Handle h = pool_add(&c->entries, (Entry){key, val, NO_HANDLE, NO_HANDLE});
    map_put(&c->index, key, h);
    lru_push_front(c, h);
}

// ---- Benchmark -----------------------------------------------------------------------

// The suite's generator.
static uint32_t xorshift32(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return *state = x;
}

// 10 million operations on a cache of 100,000: 70% gets, 30% puts, keys uniform below
// 200,000. Each operation draws its key, then its kind; a put stores the operation's
// number. Checksum: hits + sum of the values found + entries left.
int main(void) {
    const size_t capacity = 100000;
    const uint32_t keys = 200000;
    const uint64_t ops = 10000000;
    uint32_t prng = 2463534242u;
    Lru cache;
    lru_init(&cache, capacity);
    uint64_t hits = 0, found = 0;
    for (uint64_t i = 0; i < ops; i++) {
        uint64_t key = xorshift32(&prng) % keys;
        if (xorshift32(&prng) % 10 < 7) {
            uint64_t v;
            if (lru_get(&cache, key, &v)) {
                hits++;
                found += v;
            }
        } else {
            lru_put(&cache, key, i);
        }
    }
    printf("%" PRIu64 "\n", hits + found + cache.entries.count);
    lru_free(&cache);
    return 0;
}
