// What a `c::` name can be that isn't called: macros, a global, a struct, a `long double`,
// a declaration with no prototype. `strlen`, `printf` and the inline `doubled` are called.
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <errno.h>

#define TWICE(x) ((x) * 2)
#define NOTHING
#define ORIGIN ((void *)0)
extern int counter;
struct point { int x, y; };
long double half(long double x);
static inline int doubled(int x) { return 2 * x; }
int legacy();
typedef unsigned long counter_t;
// Past 64 bits, which no number here holds.
#define WIDE ((__int128)1 << 100)
#define HUGE_RATIO 1e999
// Defined here with `...`: no wrapper passes its arguments on.
static inline int logged(const char *fmt, ...) { return 0; }
// A variable C declares `const`, an array, a function pointer.
extern const int limit;
extern char *names[2];
extern int (*hook)(int);
// A function by no name of its own: what `hook` points to.
#define through (*hook)
// A function pointer, called with no arguments, and a function only another version of
// the library declares.
#define current_hook ((int (*)(void))hook)
#define renamed_away gone_in_this_version
