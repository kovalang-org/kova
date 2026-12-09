// Calls the library of this case through numparse.h.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "numparse.h"

int main(void) {
    const char *small = "123", *big = "99999999999999999999";
    printf("parsed \"%s\": %lld\n", small, (long long)numparse_parse(small, strlen(small)));
    printf("parsed a number past an i64: %lld\n", (long long)numparse_parse(big, strlen(big)));
    printf("numbers parsed: %d\n", numparse_parsed());
    const uint32_t xs[] = {5, 6, 7};
    printf("sum: %u\n", numparse_sum(xs, 3));
    return 0;
}
