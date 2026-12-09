#include "c.h"

static _Thread_local uint64_t *saved;

void remember_word(uint64_t *word) {
    saved = word;
}

uint64_t overwrite_word(void) {
    *saved = 91;
    saved = 0;
    return 0;
}
