#include <assert.h>
#include "app.h"

int main(void) {
    assert(through_c() == 42);
    assert(resume() == 7);
    return 0;
}
