#include <math.h>
#include <stdio.h>

#include "../c.h"

static volatile double two = 2.0;
static int runs;

__attribute__((constructor)) static void hello(void) {
    runs++;
    printf("C before main: sqrt(2) = %.6f\n", sqrt(two));
    fflush(stdout);
}

int constructor_runs(void) { return runs; }
