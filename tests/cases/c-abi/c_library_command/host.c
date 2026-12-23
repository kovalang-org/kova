#include <assert.h>
#include <stdio.h>

#include "tally.h"

int main(void) {
    assert(tally_total(20, 4) == 24);
    puts("the C host links the library, not the command");
}
