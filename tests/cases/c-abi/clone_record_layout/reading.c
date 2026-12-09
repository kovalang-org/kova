#include "c.h"
#include <string.h>

static uint32_t clones;
void note_clone(void) { ++clones; }
uint32_t clone_calls(void) { return clones; }

void stamp_reading(struct reading *r) {
    memset(r, 0x5d, sizeof *r);
    r->kind = 3;
    r->scale = 2.5;
    r->value = 7;
}

uint32_t exact_reading(const struct reading *r) {
    struct reading expected;
    stamp_reading(&expected);
    return memcmp(r, &expected, sizeof expected) == 0;
}
