#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "c_handles.h"

static void add(void *ctx, uint32_t x) { *(uint32_t *)ctx += x; }

int main(int argc, char **argv) {
    if (argc == 1) {
        Holder *h = holder_new(3);
        assert(holder_sum(h) == 1 + 2 + 3 + 6);
        uint32_t visited = 0;
        holder_visit(h, add, &visited);
        assert(visited == 6);
        holder_push(h, 10);
        assert(holder_sum_or(h, 99) == 22 && holder_sum_or(NULL, 99) == 99);
        // Given up and handed back: `h` is no longer C's.
        Holder *renewed = holder_renew(h);
        assert(holder_sum(renewed) == 22 && handle_drops() == 0);
        assert(holder_take(renewed) == 22 && handle_drops() == 1);
        assert(holder_maybe(0) == NULL);
        Holder *maybe = holder_maybe(2);
        assert(holder_sum(maybe) == 1 + 2 + 6);
        holder_free(maybe);
        holder_free(NULL);
        assert(handle_drops() == 2);

        Count *c = count_new(7);
        assert(count_get(c) == 7);
        count_free(c);
        count_free(NULL);

        assert(shape_new(0) == NULL && shape_area(NULL) == 0);
        Shape *s = shape_new(3);
        assert(shape_area(s) == 9 + 6);
        shape_free(s);
        Shape *dot = shape_dot();
        assert(shape_area(dot) == 1);
        shape_free(dot);

        Color *red = color_new(false), *green = color_new(true);
        assert(color_take(red) == 1 && color_take(green) == 2 && color_take(NULL) == 0);
        assert(shape_take(shape_new(2)) == 4 + 6 && shape_take(shape_dot()) == 1 && shape_take(NULL) == 0);
        Holder *kept = holder_pick(holder_new(1), holder_new(4));
        assert(holder_sum(kept) == 10 + 6 && handle_drops() == 3);
        kept = holder_pick(kept, NULL);
        assert(holder_sum(kept) == 10 + 6 && handle_drops() == 3);
        holder_free(kept);
        assert(handle_drops() == 4);
        puts("handles agree");
        return 0;
    }
    // A NULL an `own` parameter refuses panics at it.
    if (!strcmp(argv[1], "take")) holder_take(NULL);
    if (!strcmp(argv[1], "shape")) shape_free(NULL);
    // So does a NULL function, before any item.
    if (!strcmp(argv[1], "visit")) {
        Holder *h = holder_new(1);
        holder_visit(h, NULL, NULL);
    }
    puts("no panic");
    return 0;
}
