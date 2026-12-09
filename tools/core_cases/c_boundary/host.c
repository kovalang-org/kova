#include "boundary.h"
#include <assert.h>
#include <stdint.h>

int main(void) {
    assert(boundary_count() == 0);
    assert(boundary_call(-7, INT64_C(7000000000000), -1900) == INT64_C(7000000000100));
    assert(boundary_count() == 1);
    assert(boundary_call(-7, -INT64_C(3000000000000), -1900) == -INT64_C(2999999999900));
    assert(boundary_count() == 2);
    return 0;
}
