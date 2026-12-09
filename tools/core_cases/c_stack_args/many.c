#include "c.h"

int64_t seven(int8_t a, uint16_t b, int32_t c, uint32_t d, int64_t e, uint8_t f, int16_t g) {
    return a == -103 && b == 54321 && c == -123456789 && d == UINT32_C(3987654321) &&
           e == -INT64_C(7000000009) && f == 231 && g == -22001 ? -INT64_C(8000000011) : 0;
}

int64_t eight(int8_t a, uint16_t b, int32_t c, uint32_t d, int64_t e, uint8_t f, int16_t g, uint64_t h) {
    return h == UINT64_C(17345678901234567890) ? seven(a, b, c, d, e, f, g) : 0;
}
