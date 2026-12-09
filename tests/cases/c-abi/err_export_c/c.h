// A number whose width differs by target: 64 bits here, 32 on Windows.
typedef unsigned long counter_t;
// A struct of `c.h`, which the library's header can't define either.
struct span {
    long lo;
    long hi;
};
// A typedef of a pointer: C's pointer under its name, which no header of ours can show.
struct gauge_s;
typedef struct gauge_s *gauge_handle;
// A number of `c.h`, which may be another on another target.
#define GAUGE_C_LIMIT 100
