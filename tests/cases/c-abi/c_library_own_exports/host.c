// Calls the library of this case through order.h: both sorts, and its comparator itself.
#include <stdint.h>
#include <stdio.h>

#include "order.h"

int main(void) {
    uint32_t xs[] = {4, 2, 3, 1};
    order_sort(xs, 4);
    printf("sorted: %u %u %u %u\n", xs[0], xs[1], xs[2], xs[3]);
    uint32_t ys[] = {9, 7, 8, 6};
    order_sort_by_c_name(ys, 4);
    printf("sorted by its C name: %u %u %u %u\n", ys[0], ys[1], ys[2], ys[3]);
    printf("compare: %d\n", order_compare(&xs[0], &xs[1]));
    return 0;
}
