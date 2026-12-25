// Calls `twice`, of a module that `public` in kova.toml doesn't list.
#include "unlisted.h"

#include <stdio.h>

int main(void) {
    printf("%u\n", twice(21));
    return 0;
}
