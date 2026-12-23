// The C this package calls: `qsort`, and `walk.c`'s functions, which call back.
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// A callback and its context, as SQLite's and libcurl's take them: C calls `visit` for each
// number, with `ctx`.
typedef void (*visit_fn)(void *ctx, int value);
void each(const int *xs, size_t n, visit_fn visit, void *ctx);

// One held in a struct beside its context, which C calls later.
struct handler {
    int (*on_event)(void *ctx, int code);
    void *ctx;
};
int fire(const struct handler *h, int code);

// What C does with text it is given: one of two values of the library's own, or a function it
// calls on its copy, as SQLite's `SQLITE_TRANSIENT`.
typedef void (*destructor)(void *);
#define KEEP_STATIC ((destructor)0)
#define KEEP_TRANSIENT ((destructor)-1)
static inline destructor keep_transient(void) { return KEEP_TRANSIENT; }
int keep(const char *text, destructor d);

// A variadic option setter, as `curl_easy_setopt`: option 1 takes a `visit_fn` and its context
// and calls it with 7.
int set_option(int option, ...);

// Calls `visit` with `ctx`, and says whether `ctx` is `at`: the address C borrowed is the
// context's own, which C may hold while the call runs.
int borrowed_at(visit_fn visit, void *ctx, const void *at);

// What a run of callbacks came to, returned whole: in registers, and through memory the caller gives.
typedef struct { int calls; void *ctx; } tally;
typedef struct { int64_t calls, first, last, sum; } wide_tally;
tally each_tally(const int *xs, size_t n, visit_fn visit, void *ctx);
wide_tally sum_of(int64_t (*step)(int64_t), int64_t (*last)(int64_t), int64_t n);

// A callback whose context C types.
struct counter {
    int (*on_count)(int *seen, int code);
};
static inline int count_once(const struct counter *c, int *seen, int code) {
    return c->on_count(seen, code);
}
