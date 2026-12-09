// Calls the library of this case through bytes.h.
#include <stdio.h>

#include "bytes.h"

int main(void) {
    uint8_t buf[4] = {0};
    fill(buf, 4, 6);
    const int64_t xs[3] = {1, 2, 3};
    bool b = false;
    flip(&b);
    ping();
    printf("fill: %d %d; sum: %lld; flip: %d\n", buf[0], buf[3], (long long)sum(xs, 3, true), b);
    // NULL with a length of 0 is an empty slice.
    fill(NULL, 0, 1);
    printf("sum(NULL, 0) = %lld\n", (long long)sum(NULL, 0, false));
    // A callback's shape: its `_` parameters are unnamed in the header.
    printf("on_row = %u\n", on_row(1, NULL, 0, 41));
    fflush(stdout);
    sum(NULL, 1, false);
    return 0;
}
