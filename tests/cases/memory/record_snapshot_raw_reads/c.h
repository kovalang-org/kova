#include <stdint.h>

struct wide_raw {
    uint64_t first, b, c, d, e, f, g, h, i, j, k;
};

struct narrow_raw {
    uint64_t first;
};

union wide_union {
    uint64_t first;
    uint64_t words[11];
};

struct raw_array {
    uint64_t words[11];
};

struct raw_wrapper {
    struct wide_raw row;
    uint64_t last;
};

struct raw_rows {
    struct wide_raw rows[2];
};

uint64_t raw_c_read(struct wide_raw row, uint64_t *word, uint64_t unused);
