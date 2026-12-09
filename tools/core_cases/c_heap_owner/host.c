#include "heap_owner.h"
#include <assert.h>

int main(void) {
    assert(heap_owner_drop_log() == 0);
    assert(heap_owner_call(3) == 6);
    assert(heap_owner_drop_log() == 3);
    assert(heap_owner_call(7) == 14);
    assert(heap_owner_drop_log() == 37);
    return 0;
}
