// Calls the library of this case through tally.h.
#include <stdio.h>

#include "tally.h"

int main(void) {
    const uint8_t bytes[2] = {65, 122};
    printf("first %d, len %zu, any %d\n", tally_first(bytes, 2), tally_len("four", 4), tally_any(bytes, 0));
    printf("same %u, flag %d\n", tally_same(7), tally_flag(0, true));
    Point p = tally_point(0, (Point){1, -2});
    Wide w = tally_wide((Wide){1.5, 2.5, 3.5}, 0.0);
    Pair r = tally_pair(bytes, 2, (Pair){0.25f, 8.0f});
    printf("point %d %d, wide %g %g %g, pair %g %g\n", p.x, p.y, w.a, w.b, w.c, r.a, r.b);
    Meter *m = tally_meter(6);
    printf("meter %u, none %u\n", tally_read(m), tally_maybe(NULL, 0));
    tally_end(m);
    return 0;
}
