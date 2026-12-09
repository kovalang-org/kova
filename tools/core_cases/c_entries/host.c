#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "c_entries.h"

int main(int argc, char **argv) {
    const uint32_t items[3] = {1, 2, 3};
    uint8_t buf[4] = {0};
    int64_t n = 10;
    uint32_t v = 21;
    if (argc == 1) {
        assert(entry_text("ab", 2, items, 3, -100) == 'a' + 'b' + 6 - 100);
        assert(entry_text(NULL, 0, NULL, 0, 0) == 0);
        entry_fill(buf, 4, 7);
        assert(buf[0] == 7 && buf[3] == 10);
        entry_fill(NULL, 0, 1);
        entry_bump(&n);
        assert(n == 15);
        assert(entry_raw(&v) == 42);
        assert(entry_maybe(NULL) == 0 && entry_maybe(&v) == 1);
        assert(entry_mix(1.5, 0.25f, -3) == -1.0);
        assert(entry_relays() == (97 + 98 + 99 + 1) * 1000 + 97 + 98 + 99 - 2);
        puts("entries agree");
        return 0;
    }
    // Each NULL the declaration refuses panics at that parameter.
    if (!strcmp(argv[1], "text")) entry_text(NULL, 2, items, 3, 0);
    if (!strcmp(argv[1], "items")) entry_text("ab", 2, NULL, 1, 0);
    if (!strcmp(argv[1], "fill")) entry_fill(NULL, 1, 0);
    if (!strcmp(argv[1], "bump")) entry_bump(NULL);
    if (!strcmp(argv[1], "raw")) entry_raw(NULL);
    puts("no panic");
    return 0;
}
