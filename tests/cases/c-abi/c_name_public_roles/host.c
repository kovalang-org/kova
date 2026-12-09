#include <assert.h>
#include "roles.h"

int main(void) {
    assert(kova_test_0(1) == 11);
    assert(kova_private_0_kova_test_0(1) == 31);
    assert(check_bridges(1) == 7);
    return 0;
}
