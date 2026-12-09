#include "overaligned.h"
#include <stdio.h>

int main(void) {
    if (probe_alignment() != 176) return 1;
    puts("wide callback results match");
    return 0;
}
