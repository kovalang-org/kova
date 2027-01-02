#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { GAP = 3 };

static int32_t substitution(uint8_t x, uint8_t y) {
    return x == y ? 2 : -1;
}

static uint64_t align(const uint8_t *a, size_t n, const uint8_t *b, size_t m,
                      bool trace, uint64_t check) {
    size_t width = m + 1, rows = trace ? n + 1 : 2;
    int32_t *table = calloc(rows * width, sizeof(*table));
    if (!table) exit(1);
    for (size_t j = 0; j < width; j++) table[j] = -GAP * (int32_t)j;
    int32_t *prev = table;
    for (size_t i = 1; i <= n; i++) {
        int32_t *cur = table + (i % rows) * width;
        cur[0] = -GAP * (int32_t)i;
        for (size_t j = 1; j < width; j++) {
            int32_t best = prev[j - 1] + substitution(a[i - 1], b[j - 1]);
            int32_t up = prev[j] - GAP, left = cur[j - 1] - GAP;
            if (up > best) best = up;
            if (left > best) best = left;
            cur[j] = best;
        }
        prev = cur;
    }
    check = check * 31 + prev[m];
    if (trace) {
        size_t i = n, j = m;
        while (i || j) {
            size_t at = i * width + j;
            int32_t score = table[at];
            if (i && j && score == table[at - width - 1] + substitution(a[i - 1], b[j - 1])) {
                i--;
                j--;
                check = check * 31 + 1;
            } else if (i && score == table[at - width] - GAP) {
                i--;
                check = check * 31 + 2;
            } else {
                j--;
                check = check * 31 + 3;
            }
        }
    }
    free(table);
    return check;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "trace") && strcmp(argv[1], "score"))) return 2;
    bool trace = !strcmp(argv[1], "trace");
    size_t count = trace ? 10 : 1, n = trace ? 4000 : 17000;
    uint32_t state = 7;
    uint64_t check = 0;
    size_t cells = 0;
    for (size_t pair = 0; pair < count; pair++) {
        uint8_t *a = malloc(n), *b = malloc(2 * n);
        if (!a || !b) return 1;
        size_t m = 0;
        for (size_t i = 0; i < n; i++) {
            state = state * 1664525u + 1013904223u;
            uint8_t base = "ACGT"[state >> 30], extra = "ACGT"[(state >> 28) & 3];
            uint32_t edit = (state >> 24) & 15;
            a[i] = base;
            if (edit == 1) b[m++] = extra;
            if (edit == 2 || edit == 3) b[m++] = extra;
            else if (edit != 0) b[m++] = base;
        }
        check = align(a, n, b, m, trace, check);
        cells += n * m;
        free(a);
        free(b);
    }
    printf("%" PRIu64 " %zu\n", check, cells);
    return 0;
}
