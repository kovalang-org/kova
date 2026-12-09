#include <stdint.h>

// C records by value into entries C calls through a pointer whose frames are
// realigned: the records C put on the stack are read through the caller's frame.
struct a32 { _Alignas(32) int64_t a; int64_t b; };  // aligned past 16, MEMORY
struct big { int64_t a, b, c; double d; };          // MEMORY: over sixteen bytes

// The entry's result home is aligned 32, so its frame is realigned.
typedef struct a32 (*make_fn)(struct big b, struct a32 x, int64_t k);
// Seven integers fill the INTEGER registers; both records follow on the stack, and
// the result home realigns the frame again. The result's `a` is 0 when every
// operand is right, else the failing check's number.
typedef struct a32 (*take_fn)(int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6, int64_t a7,
                           struct a32 x, struct big b);

// 0 when the entry got and returned what C expects; else the failing check's number.
int32_t call_make(make_fn f);
int32_t call_take(take_fn f);
