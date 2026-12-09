#include "c.h"

double mixed_even(double d0, int8_t i0, double d1, int8_t i1, double d2, int8_t i2,
                  double d3, int8_t i3, double d4, int8_t i4, double d5, int8_t i5,
                  double d6, int8_t i6, double d7, double d8) {
    return d0 == 0.875 && i0 == -101 && d1 == 1.875 && i1 == -98 && d2 == 2.875 && i2 == -95 &&
           d3 == 3.875 && i3 == -92 && d4 == 4.875 && i4 == -89 && d5 == 5.875 && i5 == -86 &&
           d6 == 6.875 && i6 == -83 && d7 == 7.875 && d8 == 8.875 ? -10.25 : 0.0;
}

int64_t mixed_odd(double d0, double d1, double d2, double d3, double d4, double d5,
                  double d6, double d7, double d8, int8_t i0, int8_t i1, int8_t i2,
                  int8_t i3, int8_t i4, int8_t i5, int8_t i6, uint16_t i7) {
    return i7 == 64001 && mixed_even(d0, i0, d1, i1, d2, i2, d3, i3, d4, i4, d5, i5, d6, i6, d7, d8) == -10.25
           ? -8000000011 : 0;
}
