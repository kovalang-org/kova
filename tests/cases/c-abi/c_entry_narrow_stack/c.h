// Exports with narrow parameters past the registers, and the C that calls them.
#include <stdbool.h>
#include <stdint.h>

// Eight integer registers' worth of arguments, the first narrow too, then eight narrow ones.
typedef int64_t (*ints_fn)(uint8_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                           int64_t, bool, uint8_t, int8_t, uint16_t, int16_t, uint32_t, int32_t,
                           uint8_t);
// Eight integer and eight double registers taken, then floats and narrow integers mixed.
typedef double (*mixed_fn)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                           int64_t, double, double, double, double, double, double, double,
                           double, float, uint8_t, double, int16_t, bool, float, int8_t);
// The export's result for a call with the convention's free bytes left as C leaves them,
// and for one with them set (on the Mac, the same call: its stack has none).
int64_t ints_plain(ints_fn f);
int64_t ints_dirtied(ints_fn f);
double mixed_plain(mixed_fn f);
double mixed_dirtied(mixed_fn f);
