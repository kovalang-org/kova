// The narrow integers this package passes, and the C that reads them and calls back with them.
#include <stdint.h>

// Each widens its argument to 32 bits as C reads it: a caller that leaves the upper bits of a
// register to the callee shows a wrong value where the convention makes them the caller's.
int32_t widen_i8(int8_t a);
int32_t widen_u8(uint8_t a);
int32_t widen_i16(int16_t a);
int32_t widen_u16(uint16_t a);
// Eight integer and eight float registers taken, then narrow values and floats on the stack.
int64_t stacked(int64_t r0, int64_t r1, int64_t r2, int64_t r3, int64_t r4, int64_t r5, int64_t r6,
                int64_t r7, double f0, double f1, double f2, double f3, double f4, double f5,
                double f6, double f7, int8_t s0, int16_t s1, uint8_t s2, int32_t s3, float s4,
                uint16_t s5, int64_t s6);
// Pairs of an `int` and a `double`, `n` of them, after the count: past the registers, nine.
double sum_pairs(int n, ...);

typedef int32_t (*narrow_fn)(int8_t, uint8_t, int16_t, uint16_t);
typedef int8_t (*result_fn)(int32_t);
typedef int64_t (*stacked_fn)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                              int64_t, double, double, double, double, double, double, double,
                              double, int8_t, int16_t, uint8_t, int32_t, float, uint16_t, int64_t);
int32_t drive_narrow(narrow_fn f);
// The export's narrow result as C reads it, widened: the callee widens it on Apple's arm64.
int32_t drive_result(result_fn f, int32_t x);
int64_t drive_stacked(stacked_fn f);
