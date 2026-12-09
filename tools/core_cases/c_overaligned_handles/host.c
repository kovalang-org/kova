#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "c_overaligned_handles.h"

int main(int argc, char **argv) {
    if (argc == 1) {
        // Several live at once, so no box lands aligned by chance alone.
        Wide *w[4];
        Page *p[4];
        for (uint64_t i = 0; i < 4; i++) {
            w[i] = wide_new(i + 1);
            p[i] = page_new(i + 1);
            assert(wide_get(w[i]) == i + 1 && page_get(p[i]) == i + 1);
        }
        assert(wide_maybe(0) == NULL && wide_get(NULL) == 0 && wide_take(NULL) == 0);
        assert(page_maybe(0) == NULL && page_get(NULL) == 0 && page_take(NULL) == 0);
        w[0] = wide_renew(w[0]);
        p[0] = page_renew(p[0]);
        assert(wide_take(w[1]) == 2 && page_take(p[1]) == 2);
        w[1] = wide_maybe(20);
        p[1] = page_maybe(20);
        for (uint64_t i = 0; i < 4; i++) {
            assert(wide_set(w[i], 10 * i + 5) && wide_get(w[i]) == 10 * i + 5);
            assert(page_set(p[i], 10 * i + 6) && page_get(p[i]) == 10 * i + 6);
        }
        for (uint64_t i = 0; i < 4; i++) assert(wide_take(w[i]) == 10 * i + 5 && page_take(p[i]) == 10 * i + 6);
        puts("overaligned handles agree");
        return 0;
    }
    // A NULL an `own` parameter refuses panics at it.
    if (!strcmp(argv[1], "wide")) wide_renew(NULL);
    if (!strcmp(argv[1], "page")) page_renew(NULL);
    puts("no panic");
    return 0;
}
