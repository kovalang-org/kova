#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { LINES = 5000000, PRINT_LINES = 1000000, SEQUENCE_LINES = 4096, SEQUENCE_PASSES = 1024 };
static const uint32_t SEED = UINT32_C(2463534242);
static const uint64_t OFFSET = UINT64_C(14695981039346656037);
static const char *const names[] = {"ash", "birch", "cedar", "dogwood", "elm", "fir", "hawthorn", "juniper"};

typedef struct { uint32_t id, name, cents, count; } Record;

static uint32_t next(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return *state = x;
}

static uint64_t mix(uint64_t hash, uint32_t value) {
    return (hash ^ value) * UINT64_C(1099511628211);
}

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(1);
    }
    return (uint64_t)ts.tv_sec * 1000000000 + (uint64_t)ts.tv_nsec;
}

static void write_failed(void) {
    fputs("stdout write failed\n", stderr);
    exit(1);
}

static void flush_stdout(void) {
    if (ferror(stdout) || fflush(stdout) == EOF) write_failed();
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "lines") && strcmp(argv[1], "fasta") && strcmp(argv[1], "print"))) {
        fputs("usage: output_volume lines|fasta|print\n", stderr);
        return 2;
    }
    uint32_t state = SEED;
    uint64_t digest = OFFSET, elapsed;
    size_t bytes;
    if (!strcmp(argv[1], "fasta")) {
        unsigned char input[SEQUENCE_LINES][61];
        for (size_t i = 0; i < SEQUENCE_LINES; i++) {
            for (size_t j = 0; j < 60; j++) input[i][j] = "ACGT"[next(&state) % 4];
            input[i][60] = '\n';
        }
        uint64_t start = monotonic_ns();
        for (size_t pass = 0; pass < SEQUENCE_PASSES; pass++) {
            for (size_t i = 0; i < SEQUENCE_LINES; i++) {
                if (fwrite(input[i], sizeof input[i], 1, stdout) != 1) write_failed();
            }
        }
        flush_stdout();
        elapsed = monotonic_ns() - start;
        bytes = sizeof input * SEQUENCE_PASSES;
        for (size_t i = 0; i < SEQUENCE_LINES; i++) {
            for (size_t j = 0; j < sizeof input[i]; j++) digest = mix(digest, input[i][j]);
        }
    } else {
        int plain = !strcmp(argv[1], "print");
        size_t n = plain ? PRINT_LINES : LINES;
        Record *input = malloc(n * sizeof *input);
        if (!input) {
            perror("malloc");
            return 1;
        }
        for (size_t i = 0; i < n; i++) {
            input[i].id = 1000000 + next(&state) % 9000000;
            input[i].name = next(&state) % 8;
            input[i].cents = 10000 + next(&state) % 90000;
            input[i].count = 100 + next(&state) % 900;
        }
        uint64_t start = monotonic_ns();
        if (plain) {
            for (size_t i = 0; i < n; i++) {
                if (printf("%" PRIu32 " %" PRIu32 "\n", input[i].id, input[i].count) < 0) write_failed();
            }
        } else {
            for (size_t i = 0; i < n; i++) {
                Record r = input[i];
                if (printf("%8" PRIu32 " %-12s %.2f %" PRIu32 "\n", r.id, names[r.name], r.cents / 100.0, r.count) < 0)
                    write_failed();
            }
        }
        flush_stdout();
        elapsed = monotonic_ns() - start;
        bytes = n * (plain ? 12 : 33);
        for (size_t i = 0; i < n; i++) {
            Record r = input[i];
            digest = mix(mix(mix(mix(digest, r.id), r.name), r.cents), r.count);
        }
        free(input);
    }
    fprintf(stderr, "%zu %" PRIu64 " %" PRIu64 "\n", bytes, digest, elapsed);
    return 0;
}
