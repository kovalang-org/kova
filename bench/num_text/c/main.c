// The Kova program's twin: the same rows, lines and output. `main [prices|roundtrip]`.
// C has no shortest form of a double: `%.17g` is the one that always reads back.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// Lines per input: `prices` reads quickly, `roundtrip` slowly.
enum { PRICE_LINES = 4000000, ROUNDTRIP_LINES = 300000 };

// xorshift32, the generator every program of the benchmark shares.
static uint32_t state = 2463534242u;

static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

static uint64_t next64(void) {
    uint64_t high = next();
    return high << 32 | next();
}

static uint64_t bits_of(double v) {
    uint64_t b;
    memcpy(&b, &v, sizeof b);
    return b;
}

static double from_bits(uint64_t b) {
    double v;
    memcpy(&v, &b, sizeof v);
    return v;
}

static long long nanos_between(struct timespec a, struct timespec b) {
    return (b.tv_sec - a.tv_sec) * 1000000000ll + (b.tv_nsec - a.tv_nsec);
}

int main(int argc, char **argv) {
    int roundtrip = argc > 1 && strcmp(argv[1], "roundtrip") == 0;
    size_t lines = roundtrip ? ROUNDTRIP_LINES : PRICE_LINES;
    int64_t *ints = malloc(lines * sizeof *ints);
    double *floats = malloc(lines * sizeof *floats);
    for (size_t k = 0; k < lines; k++) {
        if (roundtrip) {
            ints[k] = (int64_t)next64();
            uint64_t bits = next64();
            while ((bits >> 52 & 0x7FF) == 0x7FF) bits = next64();
            floats[k] = from_bits(bits);
        } else {
            ints[k] = next() % 1000000;
            floats[k] = (double)(next() % 100000000) / 100.0;
        }
    }

    struct timespec t0, t1, t2;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    size_t cap = 1 << 16, len = 0;
    char *text = malloc(cap);
    for (size_t k = 0; k < lines; k++) {
        // A line is at most 20 + 1 + 24 + 1 bytes, plus the NUL.
        if (cap - len < 64) text = realloc(text, cap *= 2);
        len += snprintf(text + len, cap - len, "%lld,%.17g\n", (long long)ints[k], floats[k]);
    }
    clock_gettime(CLOCK_MONOTONIC, &t1);

    uint64_t int_sum = 0, float_sum = 0;
    const char *p = text, *end = text + len;
    size_t at = 0;
    for (; p < end; at++) {
        char *stop;
        long long i = strtoll(p, &stop, 10);
        if (*stop != ',') break;
        double f = strtod(stop + 1, &stop);
        if (*stop != '\n' || at >= lines || i != ints[at] || bits_of(f) != bits_of(floats[at])) break;
        int_sum += (uint64_t)i;
        float_sum += bits_of(f);
        p = stop + 1;
    }
    clock_gettime(CLOCK_MONOTONIC, &t2);
    if (p != end || at != lines) {
        fprintf(stderr, "line %zu does not read back\n", at + 1);
        return 1;
    }
    printf("%llu %llu %lld %lld\n", (unsigned long long)int_sum, (unsigned long long)float_sum,
           nanos_between(t0, t1), nanos_between(t1, t2));
    free(text);
    free(floats);
    free(ints);
    return 0;
}
