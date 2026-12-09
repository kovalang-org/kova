#include "c_stack_entries.h"
#include <assert.h>
#include <stdint.h>

int main(void) {
    assert(stack_direct(-101, -18001, 63001, -12345678, UINT64_C(18446744073709551234), 250, -22001) == -22001);
    assert(stack_direct(-101, -18001, 63001, -12345678, UINT64_C(18446744073709551234), 250, -22123) == -22123);
    assert(stack_relay() == -22001);
    return 0;
}
