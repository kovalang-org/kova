#include <assert.h>
#include "probe.h"

int main(void) {
    assert(kova_c_call_5_probeincrement(41) == 42);
    return 0;
}
