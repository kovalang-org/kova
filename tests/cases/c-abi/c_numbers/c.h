// The C this package uses: two of the C library's headers, and a few declarations by hand.
#include <stdlib.h>
#include <ctype.h>
#include <stdio.h>

enum shape { SHAPE_POINT, SHAPE_LINE = 2, SHAPE_PLANE };
typedef unsigned long counter;
#define GREETING "hello"
#define RATIO 0.25
#define LIMIT (1 << 10)
// A C name that is a reserved word here.
enum direction { in = 1, out = 2 };
// A macro that renames a function, as zlib's `Z_PREFIX` does: `c::magnitude` is `labs`.
#define magnitude labs
// An enum of a fixed type, which is that type.
enum level : unsigned char { LEVEL_LOW = 1, LEVEL_HIGH = 200 };
// A bit pattern C writes as an `unsigned int`, which an `i32` holds only wrapped.
#define HIGH_BIT 0x80000000u
