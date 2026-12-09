// Calls the library of this case through shared.h.
#include <stdio.h>

#include "shared.h"

// A name the library's C defines too, which it keeps to itself.
int twice(int x) { return x + x + 1; }

int main(void) {
    printf("quad: %d\n", shared_quad(3));
    printf("eight: %d\n", shared_eight(3));
    printf("calls: %d\n", shared_calls());
    printf("the host's twice: %d\n", twice(1));
    return 0;
}
