#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { VOCABULARY = 100000, TOKENS = 20000000, SORT_PASSES = 8, TABLE_SIZE = 1 << 18 };
static const uint64_t OFFSET = UINT64_C(14695981039346656037);
static uint32_t state = 2463534242u;

typedef struct { char word[15]; size_t len; } Word;
typedef struct { char *word; size_t len; uint32_t count; } Entry;

static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static Word *vocabulary(void) {
    Word *words = malloc(VOCABULARY * sizeof *words);
    for (uint32_t rank = 0; rank < VOCABULARY; rank++) {
        size_t min_len = rank < 676 ? 2 : rank < 17576 ? 3 : 4;
        size_t len = 2 + next() % 13;
        if (len < min_len) len = min_len;
        uint32_t code = rank;
        for (size_t i = 0; i < len; i++) {
            words[rank].word[i] = 'a' + (i < 4 ? code % 26 : next() % 26);
            code /= 26;
        }
        words[rank].word[len] = '\0';
        words[rank].len = len;
    }
    return words;
}

static size_t draw_rank(void) {
    uint32_t band = 1u << (next() % 17);
    uint32_t rest = VOCABULARY + 1 - band;
    uint32_t width = band < rest ? band : rest;
    return band - 1 + next() % width;
}

static char *corpus(const Word *words, size_t *len) {
    char *text = malloc((size_t)TOKENS * 15);
    char *end = text;
    for (int i = 0; i < TOKENS; i++) {
        const Word *word = &words[draw_rank()];
        memcpy(end, word->word, word->len);
        end += word->len;
        *end++ = i % 16 == 15 ? '\n' : ' ';
    }
    *len = (size_t)(end - text);
    return text;
}

static uint64_t mix(uint64_t hash, uint64_t value) {
    return (hash ^ value) * UINT64_C(1099511628211);
}

static uint64_t hash_bytes(uint64_t hash, const char *bytes, size_t len) {
    for (size_t i = 0; i < len; i++) hash = mix(hash, (unsigned char)bytes[i]);
    return hash;
}

static Entry *count_words(const char *text, size_t len) {
    Entry *table = calloc(TABLE_SIZE, sizeof *table);
    const char *end = text + len;
    for (const char *word = text; word < end;) {
        const char *sep = word;
        while (*sep != ' ' && *sep != '\n') sep++; // Every generated word has a separator.
        size_t n = (size_t)(sep - word);
        size_t i = hash_bytes(OFFSET, word, n) & (TABLE_SIZE - 1);
        while (table[i].word && (table[i].len != n || memcmp(table[i].word, word, n) != 0)) {
            i = (i + 1) & (TABLE_SIZE - 1);
        }
        if (!table[i].word) {
            char *key = malloc(n + 1);
            memcpy(key, word, n);
            key[n] = '\0';
            table[i] = (Entry){key, n, 0};
        }
        table[i].count++;
        word = sep + 1;
    }
    return table;
}

static Entry *sort_input(const Word *words, size_t *len) {
    uint32_t *counts = calloc(VOCABULARY, sizeof *counts);
    size_t *order = malloc(VOCABULARY * sizeof *order);
    size_t n = 0;
    for (int i = 0; i < TOKENS / SORT_PASSES; i++) {
        size_t rank = draw_rank();
        if (counts[rank]++ == 0) order[n++] = rank;
    }
    Entry *entries = malloc(n * sizeof *entries);
    for (size_t i = 0; i < n; i++) {
        size_t rank = order[i];
        entries[i] = (Entry){strdup(words[rank].word), words[rank].len, counts[rank]};
    }
    free(order);
    free(counts);
    *len = n;
    return entries;
}

static int compare_entries(const void *a, const void *b) {
    const Entry *x = a, *y = b;
    if (x->count != y->count) return x->count > y->count ? -1 : 1;
    return strcmp(x->word, y->word);
}

static uint64_t hash_entries(uint64_t hash, const Entry *entries, size_t len) {
    hash = mix(hash, len);
    for (size_t i = 0; i < len; i++) {
        const Entry *e = &entries[i];
        hash = mix(hash, e->len);
        hash = hash_bytes(hash, e->word, e->len);
        hash = mix(hash, e->count);
    }
    return hash;
}

static void free_entries(Entry *entries, size_t len) {
    for (size_t i = 0; i < len; i++) free(entries[i].word);
    free(entries);
}

static int64_t nanos_since(struct timespec start) {
    struct timespec end;
    clock_gettime(CLOCK_MONOTONIC, &end);
    return (end.tv_sec - start.tv_sec) * INT64_C(1000000000) + end.tv_nsec - start.tv_nsec;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "count") != 0 && strcmp(argv[1], "sort") != 0)) {
        fputs("usage: string_keys count|sort\n", stderr);
        return 2;
    }
    Word *words = vocabulary();
    uint64_t input = OFFSET, output = OFFSET;
    int64_t nanos;
    struct timespec start;
    if (strcmp(argv[1], "count") == 0) {
        size_t text_len;
        char *text = corpus(words, &text_len);
        clock_gettime(CLOCK_MONOTONIC, &start);
        Entry *table = count_words(text, text_len);
        nanos = nanos_since(start);
        input = hash_bytes(input, text, text_len);
        free(text);
        size_t n = 0;
        for (size_t i = 0; i < TABLE_SIZE; i++) {
            if (table[i].word) table[n++] = table[i];
        }
        qsort(table, n, sizeof *table, compare_entries);
        output = hash_entries(output, table, n);
        free_entries(table, n);
    } else {
        Entry *batches[SORT_PASSES];
        size_t lengths[SORT_PASSES];
        for (size_t i = 0; i < SORT_PASSES; i++) {
            batches[i] = sort_input(words, &lengths[i]);
            input = hash_entries(input, batches[i], lengths[i]);
        }
        clock_gettime(CLOCK_MONOTONIC, &start);
        for (size_t i = 0; i < SORT_PASSES; i++) {
            qsort(batches[i], lengths[i], sizeof *batches[i], compare_entries);
        }
        nanos = nanos_since(start);
        for (size_t i = 0; i < SORT_PASSES; i++) {
            output = hash_entries(output, batches[i], lengths[i]);
            free_entries(batches[i], lengths[i]);
        }
    }
    free(words);
    printf("%" PRIu64 " %" PRIu64 " %" PRId64 "\n", input, output, nanos);
}
