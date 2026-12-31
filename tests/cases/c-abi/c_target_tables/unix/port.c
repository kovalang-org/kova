#include <math.h>
int port(void) {
    volatile double n = 4;
    return (int)sqrt(n);
}
