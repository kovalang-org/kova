// Calls the library of this case through angles.h, beside the C library's `sin` and a
// function of its own under the name `std`'s C has inside the library: none of those is
// global there, so they don't meet.
#include <math.h>
#include <stdio.h>

#include "angles.h"

double kova_math_sin(double x) {
    return x + 1.0;
}

int main(int argc, char **argv) {
    (void)argv;
    // An argument the C compiler can't fold, so the C library's `sin` is called.
    double x = 0.5 * argc;
    printf("degrees(1, 1): %.17g, sine(30): %.17g\n", degrees(1.0, 1.0), sine(30.0));
    printf("the C library's sin(0.5): %.17g, the host's own: %.17g\n", sin(x), kova_math_sin(x));
    return 0;
}
