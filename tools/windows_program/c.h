// A route of straight legs, and the C that walks it: `route.c`.
#include <stdbool.h>
#include <stdint.h>

// By value it is wider than a register, so Windows' C passes the address of a copy.
struct leg { double x0, y0, x1, y1; };
// By value it fits one register.
struct mark { int32_t leg; float slope; };
// Passed by its address: C counts in it, and so does each call back.
struct totals { int64_t legs, stones; double length; float steepest; };

// Called for each leg of a route; gives the leg's length.
typedef double (*leg_fn)(struct totals *totals, struct leg leg, struct mark mark, int64_t walkers, double scale, bool last);
// Called for each half of a number, down to one; `at` is what is left.
typedef int64_t (*half_fn)(int64_t at, int64_t walkers);

// The first leg, written where the caller says: it is too wide for a register.
struct leg route_start(float x, int32_t y);
// The last three arguments go on the stack.
double route_walk(leg_fn on_leg, struct totals *totals, int32_t legs, int64_t walkers, double scale, struct mark first, struct leg start);
int64_t route_halve(half_fn on_half, int64_t at, int64_t walkers);
