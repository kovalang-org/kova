// The Kova program's twin: the same inputs, kernels, passes and output.
// `main sum|dot|histogram|prefix|adler`.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Items per kernel's input: each array fits in a core's L2 cache.
enum { ITEMS = 32768, BYTES = 262144 };
// Passes per kernel: each kernel takes 0.1 to 0.3 s in Kova.
enum { SUM_PASSES = 20000, DOT_PASSES = 10000, HISTOGRAM_PASSES = 1000, PREFIX_PASSES = 10000, ADLER_PASSES = 2000 };
// zlib's NMAX: the most bytes before Adler-32's sums must be reduced to stay within 32 bits.
enum { ADLER_BLOCK = 5552, ADLER_MOD = 65521 };
static const char USAGE[] = "usage: int_loops sum|dot|histogram|prefix|adler\n";

// xorshift32, the generator every program of the benchmark shares.
static uint32_t state = 2463534242u;

static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static int64_t sum(const int64_t *xs, size_t n) {
    int64_t total = 0;
    for (size_t i = 0; i < n; i++) total += xs[i];
    return total;
}

static int64_t dot(const int32_t *xs, const int32_t *ys, size_t n) {
    int64_t total = 0;
    for (size_t i = 0; i < n; i++) total += (int64_t)xs[i] * ys[i];
    return total;
}

static void histogram(const uint8_t *bytes, size_t n, uint32_t counts[256]) {
    memset(counts, 0, 256 * sizeof counts[0]);
    for (size_t i = 0; i < n; i++) counts[bytes[i]]++;
}

// Replaces each item with the sum of it and every item before it.
static void prefix(int64_t *xs, size_t n) {
    int64_t total = 0;
    for (size_t i = 0; i < n; i++) {
        total += xs[i];
        xs[i] = total;
    }
}

static uint32_t adler32(const uint8_t *bytes, size_t n) {
    uint32_t a = 1, b = 0;
    for (size_t at = 0; at < n; at += ADLER_BLOCK) {
        size_t end = n - at < ADLER_BLOCK ? n : at + ADLER_BLOCK;
        for (size_t i = at; i < end; i++) {
            a += bytes[i];
            b += a;
        }
        a %= ADLER_MOD;
        b %= ADLER_MOD;
    }
    return b << 16 | a;
}

// Folds one result into the checksum.
static uint64_t mix(uint64_t check, uint64_t result) {
    return check * 31 + result;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fputs(USAGE, stderr);
        return 2;
    }
    const char *kernel = argv[1];
    int64_t *values = malloc(ITEMS * sizeof *values);
    int32_t *xs = malloc(ITEMS * sizeof *xs);
    int32_t *ys = malloc(ITEMS * sizeof *ys);
    for (size_t i = 0; i < ITEMS; i++) {
        values[i] = (int64_t)(next() % 2000001) - 1000000;
        xs[i] = (int32_t)(next() % 2000001) - 1000000;
        ys[i] = (int32_t)(next() % 2000001) - 1000000;
    }
    uint8_t *bytes = malloc(BYTES);
    for (size_t i = 0; i < BYTES; i++) bytes[i] = next() >> 24;
    uint64_t check = 0;
    struct timespec start, end;
    clock_gettime(CLOCK_MONOTONIC, &start);
    // Each pass first flips the low bit of one input item, so no pass repeats another's work: no compiler can run a
    // kernel once and reuse its result.
    if (strcmp(kernel, "sum") == 0) {
        for (int pass = 0; pass < SUM_PASSES; pass++) {
            values[pass % ITEMS] ^= 1;
            check = mix(check, (uint64_t)sum(values, ITEMS));
        }
    } else if (strcmp(kernel, "dot") == 0) {
        for (int pass = 0; pass < DOT_PASSES; pass++) {
            xs[pass % ITEMS] ^= 1;
            check = mix(check, (uint64_t)dot(xs, ys, ITEMS));
        }
    } else if (strcmp(kernel, "histogram") == 0) {
        for (int pass = 0; pass < HISTOGRAM_PASSES; pass++) {
            bytes[pass % BYTES] ^= 1;
            uint32_t counts[256];
            histogram(bytes, BYTES, counts);
            for (int i = 0; i < 256; i++) check = mix(check, counts[i]);
        }
    } else if (strcmp(kernel, "prefix") == 0) {
        int64_t *work = malloc(ITEMS * sizeof *work);
        for (int pass = 0; pass < PREFIX_PASSES; pass++) {
            values[pass % ITEMS] ^= 1;
            memcpy(work, values, ITEMS * sizeof *work);
            prefix(work, ITEMS);
            check = mix(check, (uint64_t)work[ITEMS - 1]);
        }
        free(work);
    } else if (strcmp(kernel, "adler") == 0) {
        for (int pass = 0; pass < ADLER_PASSES; pass++) {
            bytes[pass % BYTES] ^= 1;
            check = mix(check, adler32(bytes, BYTES));
        }
    } else {
        fputs(USAGE, stderr);
        return 2;
    }
    clock_gettime(CLOCK_MONOTONIC, &end);
    long long nanos = (end.tv_sec - start.tv_sec) * 1000000000ll + (end.tv_nsec - start.tv_nsec);
    printf("%llu %lld\n", (unsigned long long)check, nanos);
    free(bytes);
    free(ys);
    free(xs);
    free(values);
    return 0;
}
