#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "metrics.h"

int main(void) {
    const char *text = "Kova";
    assert(total(20, 22) == 42);
    assert(memo(7) == 7);
    assert(string_len(text, strlen(text)) == 4);
    puts("called total, memo and string_len");
    return 0;
}
