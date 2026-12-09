#include "c.h"

uint64_t raw_c_read(struct wide_raw row, uint64_t *word, uint64_t unused) {
    *word = 138;
    return row.first + unused;
}
