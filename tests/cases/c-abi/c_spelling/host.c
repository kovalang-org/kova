// Calls each export of the library, one of a module `public` doesn't list and one with an `io`.
#include "spell.h"

#include <stdio.h>

static void moved(void *ctx, int32_t x) {
    *(int32_t *)ctx = x;
}

int main(void) {
    int32_t seen = 0;
    Pen *pen = spell_pen(3);
    spell_on_move(pen, moved, &seen);
    Point at = spell_move(pen, 4);
    printf("at %d,%d, seen %d\n", at.x, at.y, seen);
    spell_free(pen);
    printf("no pen: %d\n", spell_pen(-1) == NULL);
    Frame frame = {{1, 1}, {6, 2}};
    printf("width %d, sum %d, pick %d, third %d\n", spell_width(frame), spell_sum(), spell_pick(4), spell_third(9));
    printf("missing directory: %d, ok: %d\n", spell_list("/no/such/path", 13) == SPELL_FAILED, SPELL_OK);
    return 0;
}
