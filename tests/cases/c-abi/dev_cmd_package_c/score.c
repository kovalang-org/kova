#include "c.h"
#include <math.h>
#include <stdio.h>

double score_root(double value) { return sqrt(value); }

__attribute__((constructor)) static void report(void) {
    volatile double value = 49;
    printf("root: %.0f\n", score_root(value));
}
