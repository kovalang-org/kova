#include <included.h>
#include "local.h"

#define FIRST 42
#define NEGATIVE (-13LL)
#define FRACTION (1.25)
#define BYTES "a\0\xff"
#define APPLY(x, y) ((x) + (y))
#define MEMBER nested.part
#define JOIN(a, b) a ## b
#define API JOIN(call_, first)

struct bits {
    volatile unsigned int odd : 3;
    unsigned int : 2;
    unsigned int next : 5;
    char label[3];
    union { float part; long double wide; } nested;
};
typedef struct bits bits_alias;
typedef const char *(*callback)(const struct bits *, ...);

enum choice { one = -1, two = 11 };
extern const int global_first;
int global_second;
int covered(int value);
int call_first(callback fn, struct bits *record);
static inline int local_call(void) { return FIRST; }
int legacy();
int call_last(bits_alias *record) { return record->next; }
// This shadows the first function and moves the last row into its slot.
#define covered 123
