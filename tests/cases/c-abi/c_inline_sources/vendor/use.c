#include "../c.h"

int32_t eight_times(int32_t x) {
    calls += 10;
    return twice(quad(x));
}
