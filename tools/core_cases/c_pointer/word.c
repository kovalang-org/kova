#include "c.h"

static uint64_t *saved;

void save_word(uint64_t *word) { saved = word; }
uint64_t *saved_word(void) { return saved; }
uint64_t read_given(const uint64_t *word) { return word ? *word : 19; }
