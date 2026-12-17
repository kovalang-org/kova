#include <stdlib.h>
#include "../c.h"

void add_step(unsigned int *items) {
    items[0] += STEP;
}

void expect_first(const unsigned int *items, unsigned int expected) {
    if (items[0] != expected) abort();
}
