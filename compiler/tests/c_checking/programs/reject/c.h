// What a `c::` name can be that this package can't use as it is written.
#include <stdint.h>

typedef unsigned long counter;
typedef void *handle;
#define LIMIT (1 << 10)
#define HIGH_BIT 0x80000000u
#define WIDE ((__int128)1 << 100)
#define TWICE(x) ((x) * 2)
extern int errors_seen;

static inline int32_t twice(int32_t x) { return 2 * x; }
static inline void touch(void) {}
static inline int logged(int32_t x, ...) { return x; }
long double half(long double x);
int legacy();
