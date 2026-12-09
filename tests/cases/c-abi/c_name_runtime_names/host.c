#include <assert.h>
#include "runtime_names.h"

int main(void) {
    assert(kova_alloc(1) == 21);
    assert(foreign_name() == 17);
    return 0;
}
