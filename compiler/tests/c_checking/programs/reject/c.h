// What a `c::` name can be that this package can't use as it is written.
#include <stdbool.h>
#include <stddef.h>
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
int32_t ping(int32_t x);
static inline size_t length(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static inline int32_t first_or(const int32_t *p, int32_t d) { return p ? *p : d; }
static inline bool flag_of(const bool *b) { return b && *b; }
static inline int32_t peek(const void *p) { return p ? 1 : 0; }
static inline void fill(char *buf) { buf[0] = 0; }
long double halfp(const long double *x);
int32_t log_line(const char *format, ...);
