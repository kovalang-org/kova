#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { KEYS = 50000, BATCHES = 12, ITEMS = 4, WORD_LEN = 12, SLOTS = 1 << 17, ROWS = 32768, PASSES = 100 };
static const uint32_t SEED = 2463534242;
static const uint64_t OFFSET = UINT64_C(14695981039346656037);
static const uint64_t REJECTED = UINT64_C(11400714819323198485);

typedef char Word[WORD_LEN + 1];
typedef size_t Picks[ITEMS];
typedef struct { char *key; char **items; } Entry;

static uint64_t now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static uint32_t next(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return *state = x;
}

static uint64_t mix(uint64_t hash, uint64_t value) {
    return (hash ^ value) * UINT64_C(1099511628211);
}

static uint64_t hash_word(uint64_t hash, const char *word) {
    for (size_t i = 0; i < WORD_LEN; ++i) hash = mix(hash, (unsigned char)word[i]);
    return hash;
}

static char *clone_word(const char *word) {
    char *copy = malloc(sizeof(Word));
    if (!copy) abort();
    return memcpy(copy, word, sizeof(Word));
}

static void nested(void) {
    Word *pool = malloc(KEYS * sizeof(*pool));
    Picks *picks = malloc(BATCHES * KEYS * sizeof(*picks));
    if (!pool || !picks) abort();
    uint32_t state = SEED;
    uint64_t digest = OFFSET;
    for (size_t i = 0; i < KEYS; ++i) {
        size_t code = i;
        for (size_t j = 0; j < 4; ++j, code /= 26) pool[i][j] = 'a' + code % 26;
        for (size_t j = 4; j < WORD_LEN; ++j) pool[i][j] = 'a' + next(&state) % 26;
        pool[i][WORD_LEN] = '\0';
        digest = hash_word(digest, pool[i]);
    }
    for (size_t i = 0; i < BATCHES * KEYS; ++i) {
        for (size_t j = 0; j < ITEMS; ++j) {
            picks[i][j] = next(&state) % KEYS;
            digest = mix(digest, picks[i][j]);
        }
    }
    uint64_t build = 0, read = 0, drop = 0, result = 0;
    uint64_t start = now();
    for (size_t batch = 0; batch < BATCHES; ++batch) {
        uint64_t before = now();
        // Probe a slot array; keep entries dense for traversal and destruction.
        Entry **slots = calloc(SLOTS, sizeof(*slots));
        Entry *entries = malloc(KEYS * sizeof(*entries));
        if (!slots || !entries) abort();
        for (size_t i = 0; i < KEYS; ++i) {
            size_t slot = hash_word(OFFSET, pool[i]) & (SLOTS - 1);
            while (slots[slot]) {
                if (strcmp(slots[slot]->key, pool[i]) == 0) abort(); // An insert-only map.
                slot = (slot + 1) & (SLOTS - 1);
            }
            Entry *entry = &entries[i];
            entry->key = clone_word(pool[i]);
            entry->items = malloc(ITEMS * sizeof(*entry->items));
            if (!entry->items) abort();
            for (size_t j = 0; j < ITEMS; ++j) {
                entry->items[j] = clone_word(pool[picks[batch * KEYS + i][j]]);
            }
            slots[slot] = entry;
        }
        uint64_t built = now();
        for (size_t i = 0; i < KEYS; ++i) {
            uint64_t h = hash_word(OFFSET, entries[i].key);
            for (size_t j = 0; j < ITEMS; ++j) h = hash_word(h, entries[i].items[j]);
            result += h;
        }
        uint64_t dropping = now();
        for (size_t i = 0; i < KEYS; ++i) {
            free(entries[i].key);
            for (size_t j = 0; j < ITEMS; ++j) free(entries[i].items[j]);
            free(entries[i].items);
        }
        free(entries);
        free(slots);
        drop += now() - dropping;
        build += built - before;
        read += dropping - built;
    }
    uint64_t elapsed = now() - start;
    free(picks);
    free(pool);
    printf("%" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
           digest, result, elapsed, build, read, drop);
}

typedef enum { OK, MISSING_CODE } ParseError;

// C has no generic value types; instantiate the same pipeline for each layout.
#define RECORD_PIPELINE(N)                                                                        \
    typedef struct { uint32_t code, index; uint64_t payload[N]; } Record##N;                      \
                                                                                                  \
    static Record##N decode##N(const Record##N *input, bool *present) {                           \
        *present = (input->code & 31) != 0;                                                       \
        if (!*present) return (Record##N){0};                                                     \
        Record##N r = *input;                                                                     \
        r.code >>= 5;                                                                             \
        return r;                                                                                 \
    }                                                                                             \
    static Record##N parse##N(const Record##N *input, ParseError *err) {                          \
        bool present;                                                                             \
        Record##N r = decode##N(input, &present);                                                 \
        *err = present ? OK : MISSING_CODE;                                                       \
        return r;                                                                                 \
    }                                                                                             \
    static Record##N normalize##N(const Record##N *input, ParseError *err) {                      \
        Record##N r = parse##N(input, err);                                                       \
        if (*err == OK) r.code ^= r.code >> 11;                                                   \
        return r;                                                                                 \
    }                                                                                             \
    static Record##N translate##N(const Record##N *input, ParseError *err) {                      \
        Record##N r = normalize##N(input, err);                                                   \
        if (*err == OK) r.code ^= r.code << 7;                                                    \
        return r;                                                                                 \
    }                                                                                             \
    static Record##N prepare##N(const Record##N *input, ParseError *err) {                        \
        Record##N r = translate##N(input, err);                                                   \
        if (*err == OK) r.code ^= r.code >> 3;                                                    \
        return r;                                                                                 \
    }                                                                                             \
    static Record##N *record_input##N(uint32_t *state, uint64_t *digest) {                        \
        Record##N *rows = malloc(ROWS * sizeof(*rows));                                           \
        if (!rows) abort();                                                                       \
        for (size_t i = 0; i < ROWS; ++i) {                                                       \
            rows[i].code = next(state);                                                           \
            rows[i].index = rows[i].code % N;                                                     \
            *digest = mix(mix(*digest, rows[i].code), rows[i].index);                             \
            for (size_t j = 0; j < N; ++j) {                                                      \
                rows[i].payload[j] = next(state);                                                 \
                *digest = mix(*digest, rows[i].payload[j]);                                       \
            }                                                                                     \
        }                                                                                         \
        return rows;                                                                              \
    }                                                                                             \
    static uint64_t fold_records##N(const Record##N *input) {                                     \
        uint64_t sum = 0;                                                                         \
        for (size_t pass = 0; pass < PASSES; ++pass) {                                            \
            for (size_t i = 0; i < ROWS; ++i) {                                                   \
                ParseError err;                                                                   \
                Record##N r = prepare##N(&input[i], &err);                                        \
                sum += err == OK ? r.code ^ r.payload[r.index] : REJECTED;                        \
            }                                                                                     \
        }                                                                                         \
        return sum;                                                                               \
    }

RECORD_PIPELINE(7)
RECORD_PIPELINE(15)
RECORD_PIPELINE(31)

static void records(void) {
    uint32_t state = SEED;
    uint64_t digest = OFFSET;
    Record7 *small = record_input7(&state, &digest);
    Record15 *medium = record_input15(&state, &digest);
    Record31 *large = record_input31(&state, &digest);
    uint64_t start = now();
    uint64_t result = fold_records7(small) + fold_records15(medium) + fold_records31(large);
    uint64_t elapsed = now() - start;
    free(large);
    free(medium);
    free(small);
    printf("%" PRIu64 " %" PRIu64 " %" PRIu64 "\n", digest, result, elapsed);
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "nested") == 0) nested();
    else if (argc == 2 && strcmp(argv[1], "records") == 0) records();
    else {
        fprintf(stderr, "usage: ownership_churn nested|records\n");
        return 2;
    }
}
