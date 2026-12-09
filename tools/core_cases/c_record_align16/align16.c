#include "c.h"

static bool aligned(const struct flagword *f) { return ((uintptr_t)f & 15) == 0; }

bool flagword_fill(struct flagword *f, unsigned level) {
    if (!aligned(f)) return false;
    f->ready = 1;
    f->level = level;
    f->weight = 0.5L;
    return true;
}

unsigned flagword_level(const struct flagword *f) {
    if (!aligned(f) || f->weight != 0.5L || !f->ready) return 99;
    return f->level;
}

void bump(uint8_t *b) { *b += 1; }
