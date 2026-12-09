#include <stdint.h>
#include <stdlib.h>

void *thing_new(uint64_t n);
void thing_free(void *t);

static void *kept;

__attribute__((constructor)) static void second(void) {
    thing_free(thing_new(1));
    kept = thing_new(2);
    if (kept == NULL) abort();
}

uint8_t second_release(void) {
    uint8_t n = kept != NULL;
    thing_free(kept);
    kept = NULL;
    return n;
}
