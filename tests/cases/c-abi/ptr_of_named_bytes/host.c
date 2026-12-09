#include <string.h>

#include "named_bytes.h"

static int32_t check_name(void *ctx, uint8_t *bytes, size_t len) {
    const char *want = ctx;
    return len == strlen(want) && memcmp(bytes, want, len) == 0;
}

int main(void) {
    char name[] = "all of the name reaches the callback";
    return call_with_name(check_name, name, name, strlen(name)) == 1 ? 0 : 1;
}
