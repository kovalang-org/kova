#include "c.h"

struct leg route_start(float x, int32_t y) { return (struct leg){x, y, x + 3.0, y + 4.0}; }

// What it holds across `on_leg` is in registers that a callee keeps.
double route_walk(leg_fn on_leg, struct totals *totals, int32_t legs, int64_t walkers, double scale, struct mark first, struct leg start) {
    double length = 0;
    for (int32_t i = 0; i < legs; i++) {
        struct leg leg = {start.x0 + i, start.y0 + i, start.x1 + i, start.y1 + i};
        struct mark mark = {first.leg + i, first.slope + (float)i / 4};
        totals->legs++;
        length += on_leg(totals, leg, mark, walkers, scale, i == legs - 1);
    }
    return length;
}

// Calls itself, so a trace meets frames of C one after another.
int64_t route_halve(half_fn on_half, int64_t at, int64_t walkers) {
    if (at <= 1) return on_half(at, walkers);
    int64_t rest = route_halve(on_half, at / 2, walkers);
    return rest + on_half(at, walkers);
}
