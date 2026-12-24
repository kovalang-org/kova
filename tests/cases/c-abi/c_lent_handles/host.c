// Prints what each C function is given: an address or NULL, and the number that lies there.
#include <stdio.h>

#include "hand.h"

static const void *last;
static int repeated;

#define SEEN(T, number)                                                  \
    static void see_##T(const T *p) {                                    \
        if (p == NULL) {                                                 \
            puts(#T " NULL");                                            \
            return;                                                      \
        }                                                                \
        printf(#T " %llu\n", (unsigned long long)number(p));             \
        repeated += p == last;                                           \
        last = p;                                                        \
    }
SEEN(Small, small_n)
SEEN(Wide, wide_n)
SEEN(Slot, slot_n)
SEEN(Cache, cache_n)

int main(void) {
    hand_small(see_Small);
    hand_wide(see_Wide);
    hand_wide_sure(see_Wide);
    hand_slot(see_Slot);
    hand_cache(see_Cache);
    last = NULL;
    repeated = 0;
    hand_twice(see_Cache, see_Wide);
    printf("same address: %d of 2\n", repeated);
}
