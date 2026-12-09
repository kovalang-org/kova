#include "c.h"

int32_t call_make(make_fn f) {
    struct a32 r = f((struct big){1, 2, 3, 4.5}, (struct a32){10, 20}, 3);
    if (r.a != 40) return 1;
    if (r.b != 60) return 2;
    return 0;
}

int32_t call_take(take_fn f) {
    struct a32 r = f(1, 2, 3, 4, 5, 6, 7, (struct a32){-8000000011, 12}, (struct big){-5, 5000000000, 6, -0.25});
    if (r.a != 0) return (int32_t)r.a;
    if (r.b != 13) return 4;
    return 0;
}
