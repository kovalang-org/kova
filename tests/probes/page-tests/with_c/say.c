#include "c.h"
#include <stdio.h>
int32_t say(int32_t x) {
    printf("C has %d\n", (int)x);
    fflush(stdout);
    return x + 1;
}
