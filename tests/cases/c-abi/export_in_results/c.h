// What the tests drive: C that calls each export of `api` by name, then by pointer.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// The number of the first call that gave a wrong result, or 0.
int call_by_name(void);

typedef uint8_t (*first_fn)(const uint8_t *, size_t);
typedef uint32_t (*same_fn)(uint32_t);
int call_first(first_fn f);
uint32_t call_same(same_fn f, uint32_t n);

struct spot {
    uint16_t row;
    double at;
};
typedef struct spot (*spot_fn)(struct spot, int8_t);
double call_spot(spot_fn f);
