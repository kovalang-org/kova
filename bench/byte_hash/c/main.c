// The Kova program's twin: the same records, hash and output. `main [order|shifts]`:
// words by one unaligned load (`memcpy`, as Zig's `std.mem.readInt` and Rust's
// `u64::from_le_bytes`) or built from their bytes by hand.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { RECORDS = 5000, RECORD = 1024, PASSES = 50 };
static const uint64_t P1 = 0x9E3779B185EBCA87ull, P2 = 0xC2B2AE3D27D4EB4Full;

static uint64_t rotl(uint64_t x, int r) { return (x << r) | (x >> (64 - r)); }
static uint64_t round_(uint64_t acc, uint64_t word) { return rotl(acc + word * P2, 31) * P1; }
static uint64_t finish(uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    return rotl(a, 1) + rotl(b, 7) + rotl(c, 12) + rotl(d, 18);
}

static uint64_t load_order(const uint8_t *b) {
    uint64_t w;
    memcpy(&w, b, 8);
    return w;
}

static uint64_t load_shifts(const uint8_t *b) {
    return (uint64_t)b[0] | (uint64_t)b[1] << 8 | (uint64_t)b[2] << 16 | (uint64_t)b[3] << 24 |
           (uint64_t)b[4] << 32 | (uint64_t)b[5] << 40 | (uint64_t)b[6] << 48 | (uint64_t)b[7] << 56;
}

#define HASH(name, load)                                                                  \
    static uint64_t name(const uint8_t *record, size_t len) {                             \
        uint64_t a = P1 + P2, b = P2, c = 0, d = 0 - P1;                                  \
        for (size_t at = 0; at < len; at += 32) {                                         \
            const uint8_t *block = record + at;                                           \
            a = round_(a, load(block));                                                   \
            b = round_(b, load(block + 8));                                               \
            c = round_(c, load(block + 16));                                              \
            d = round_(d, load(block + 24));                                              \
        }                                                                                 \
        return finish(a, b, c, d);                                                        \
    }
HASH(hash_order, load_order)
HASH(hash_shifts, load_shifts)

int main(int argc, char **argv) {
    size_t n = (size_t)RECORDS * RECORD;
    uint8_t *data = malloc(n);
    uint64_t seed = 7;
    for (size_t i = 0; i < n; i++) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        data[i] = (uint8_t)(seed >> 56);
    }
    int shifts = argc > 1 && strcmp(argv[1], "shifts") == 0;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint64_t check = 0;
    for (int p = 0; p < PASSES; p++)
        for (size_t at = 0; at < n; at += RECORD)
            check = check * 31 + (shifts ? hash_shifts(data + at, RECORD) : hash_order(data + at, RECORD));
    clock_gettime(CLOCK_MONOTONIC, &t1);
    long long nanos = (t1.tv_sec - t0.tv_sec) * 1000000000ll + (t1.tv_nsec - t0.tv_nsec);
    printf("%llu %lld\n", (unsigned long long)check, nanos / PASSES);
    free(data);
    return 0;
}
