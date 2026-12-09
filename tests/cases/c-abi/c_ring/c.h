// The C `Kept` reaches, `memcpy`, and the type of the callback it holds, as a C library
// declares one; `malloc` and `free`, which the tests reach.
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef void (*ring_on_full_fn)(void *ctx, const uint8_t *data, size_t len);
typedef size_t (*text_count_fn)(const char *text, size_t len);

struct imported_reading {
    double volts;
    uint64_t sample;
};

typedef struct imported_reading (*imported_read_fn)(struct imported_reading, const uint32_t *);

static inline struct imported_reading adjust_imported(struct imported_reading r, const uint32_t *delta) {
    r.volts *= 2;
    r.sample += *delta;
    return r;
}

static inline imported_read_fn get_imported_read(void) {
    return adjust_imported;
}
