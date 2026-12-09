#include <stdint.h>

// A pointer field is an INTEGER eightbyte, NULL included: INTEGER twice;
// INTEGER then SSE, or SSE then INTEGER; more than two eightbytes, MEMORY; a
// function pointer, first or second.
struct span { const int32_t *data; int32_t count; };
struct weighted { const double *at; double w; };
struct triple { int32_t *a; int64_t b; int32_t *c; };
typedef int32_t (*step_fn)(int32_t);
struct action { step_fn op; int32_t arg; };
struct scaled { double w; const int32_t *at; };
struct steps { step_fn first; step_fn then; };

struct span make_span(const int32_t *data, int32_t count);
struct weighted make_weighted(const double *at, double w);
struct triple make_triple(int32_t *a, int64_t b);
struct action make_action(int32_t arg, int present);
struct scaled make_scaled(double w, const int32_t *at);
struct steps make_steps(int first, int then);
int32_t run_action(step_fn op, int32_t arg);
