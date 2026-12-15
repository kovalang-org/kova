#define _POSIX_C_SOURCE 200809L
#include <inttypes.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// For a diagnostic with the same libm implementation as Kova, link its
// shipped libkova-std.a and call the archive's math symbols directly.
#ifdef KOVA_LIBM
extern double kova_math_exp(double);
extern double kova_math_log(double);
extern double kova_math_sin(double);
extern double kova_math_cos(double);
#define exp kova_math_exp
#define log kova_math_log
#define sin kova_math_sin
#define cos kova_math_cos
#endif

enum { OPTIONS = 8192, PRICE_PASSES = 1220, ROWS = 32, WIDTH = 1000,
       SOFTMAX_PASSES = 1600, ANGLES = 8192, TRIG_PASSES = 2800 };

typedef struct { uint32_t state; uint64_t digest; } Rng;
typedef struct { double spot, strike, years; } Option;
typedef struct { double sine, cosine; } Angles;

static double unit(Rng *rng) {
    uint32_t x = rng->state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    rng->state = x;
    rng->digest = (rng->digest ^ x) * UINT64_C(1099511628211);
    return (double)x / 4294967296.0;
}

static int64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void report(Rng rng, double a, double b, double scale, int64_t start) {
    int64_t elapsed = now_ns() - start;
    printf("%" PRIu64 " %.0f %.0f %" PRId64 "\n", rng.digest, round(a * scale), round(b * scale), elapsed);
}

static double normal_cdf(double x) {
    double z = fabs(x);
    double k = 1.0 / (1.0 + 0.2316419 * z);
    double p = k * (0.319381530 + k * (-0.356563782 + k * (1.781477937 + k * (-1.821255978 + k * 1.330274429))));
    double tail = 0.3989422804014327 * exp(-0.5 * z * z) * p;
    return x < 0.0 ? tail : 1.0 - tail;
}

static void blackscholes(Rng rng) {
    const double rate = 0.05, vol = 0.2;
    Option input[OPTIONS];
    for (size_t i = 0; i < OPTIONS; ++i) {
        double spot = 50.0 + 100.0 * unit(&rng);
        double strike = 50.0 + 100.0 * unit(&rng);
        input[i] = (Option){spot, strike, 0.25 + 4.0 * unit(&rng)};
    }
    double calls = 0.0, puts = 0.0;
    int64_t start = now_ns();
    for (int pass = 0; pass < PRICE_PASSES; ++pass) {
        for (size_t i = 0; i < OPTIONS; ++i) {
            Option o = input[i];
            double v = vol * sqrt(o.years);
            double d1 = (log(o.spot / o.strike) + (rate + 0.5 * vol * vol) * o.years) / v;
            double d2 = d1 - v;
            double n1 = normal_cdf(d1), n2 = normal_cdf(d2);
            double strike = o.strike * exp(-rate * o.years);
            calls += o.spot * n1 - strike * n2;
            puts += strike * (1.0 - n2) - o.spot * (1.0 - n1);
        }
    }
    report(rng, calls, puts, 1.0, start);
}

static void softmax(Rng rng) {
    double input[ROWS][WIDTH], weights[WIDTH];
    for (size_t i = 0; i < ROWS; ++i)
        for (size_t j = 0; j < WIDTH; ++j)
            input[i][j] = 20.0 * unit(&rng) - 10.0;

    double mass = 0.0, squares = 0.0;
    int64_t start = now_ns();
    for (int pass = 0; pass < SOFTMAX_PASSES; ++pass) {
        for (size_t i = 0; i < ROWS; ++i) {
            const double *row = input[i];
            double max = row[0];
            for (size_t j = 1; j < WIDTH; ++j)
                max = fmax(max, row[j]);
            double sum = 0.0;
            for (size_t j = 0; j < WIDTH; ++j) {
                double weight = exp(row[j] - max);
                weights[j] = weight;
                sum += weight;
            }
            double inverse = 1.0 / sum;
            for (size_t j = 0; j < WIDTH; ++j) {
                double p = weights[j] * inverse;
                mass += p;
                squares += p * p;
            }
        }
    }
    report(rng, mass, squares, 1000.0, start);
}

static void trig(Rng rng) {
    Angles input[ANGLES];
    for (size_t i = 0; i < ANGLES; ++i) {
        const double scales[] = {0.5, 1000.0, 1000000.0};
        double scale = scales[i % 3];
        double sine = (2.0 * unit(&rng) - 1.0) * scale;
        input[i] = (Angles){sine, (2.0 * unit(&rng) - 1.0) * scale};
    }
    double sines = 0.0, cosines = 0.0;
    int64_t start = now_ns();
    for (int pass = 0; pass < TRIG_PASSES; ++pass) {
        for (size_t i = 0; i < ANGLES; ++i) {
            sines += sin(input[i].sine);
            cosines += cos(input[i].cosine);
        }
    }
    report(rng, sines, cosines, 1000.0, start);
}

int main(int argc, char **argv) {
    Rng rng = {0x12345678, UINT64_C(14695981039346656037)};
    if (argc == 2 && strcmp(argv[1], "blackscholes") == 0) blackscholes(rng);
    else if (argc == 2 && strcmp(argv[1], "softmax") == 0) softmax(rng);
    else if (argc == 2 && strcmp(argv[1], "trig") == 0) trig(rng);
    else {
        fputs("usage: math_fns blackscholes|softmax|trig\n", stderr);
        return 2;
    }
    return 0;
}
