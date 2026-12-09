#include "../c.h"
#include <stdlib.h>

void *thing_new(uint64_t n);
void thing_free(void *t);
uint8_t second_release(void);

static void *kept;

__attribute__((constructor)) static void first(void) {
    kept = thing_new(40);
    if (kept == NULL) abort();
}

uint8_t release_kept(void) {
    uint8_t n = kept != NULL;
    thing_free(kept);
    kept = NULL;
    return n + second_release();
}
