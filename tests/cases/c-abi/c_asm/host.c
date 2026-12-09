// Calls the library of this case through wide.h, linked as the header says.
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>

#include "wide.h"

// A name `vendor/mulhi.S` defines too: the library keeps its own local, so the two don't meet.
uint64_t mul_high(uint64_t a, uint64_t b) {
    return a * b;
}

int main(void) {
    printf("the library's high half: %#" PRIx64 "\n", wide_mul_high(UINT64_MAX, UINT64_MAX));
    printf("the host's own mul_high: %" PRIu64 "\n", mul_high(3, 5));
    return 0;
}
