// Calls the library of this case through ring.h, comparing each status with its name.
#include <stdio.h>

#include "ring.h"

// The constants are macros of their C types, which `#if` reads.
#if RING_CAPACITY != 4 || RING_LAST != 3 || RING_FULL >= 0 || RING_LOWEST >= 0
#error "ring.h's constants"
#endif
#if RING_HIGH_BITS >> 48 != 0xFFFF || RING_SPAN != 4000000000u || RING_SMALLEST != -128
#error "ring.h's wider constants"
#endif

_Static_assert(RING_LOWEST == INT64_MIN && RING_WIDE == UINT16_MAX && RING_VERSION == 1, "ring.h's limits");

static const char *said(int32_t status) {
    switch (status) {
    case RING_OK:
        return "RING_OK";
    case RING_FULL:
        return "RING_FULL";
    case RING_EMPTY:
        return "RING_EMPTY";
    }
    return "unknown";
}

int main(void) {
    Ring *ring = ring_new();
    for (uint8_t b = 1; b <= RING_CAPACITY + 1; b++) printf("push %u: %s\n", b, said(ring_push(ring, b)));
    uint8_t out = 0;
    int32_t status;
    while ((status = ring_take(ring, &out)) == RING_OK) printf("take: %u\n", out);
    printf("take: %s\n", said(status));
    ring_free(ring);
    printf("high bits: %#llx, lowest: %lld\n", (unsigned long long)RING_HIGH_BITS, (long long)RING_LOWEST);
    return 0;
}
