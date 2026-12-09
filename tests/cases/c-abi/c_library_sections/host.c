// Calls the library of this case through hooks.h, linked as the header says.
#include <stdio.h>

#include "hooks.h"

int main(void) {
    printf("the linker set's sum: %d\n", hooks_sum());
    printf("the constructor ran: %s\n", hooks_ready() == 42 ? "yes" : "no");
    printf("sin(0): %g\n", hooks_sine(0.0));
    return 0;
}
