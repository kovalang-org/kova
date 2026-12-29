// Calls the library of this case through texts.h.
#include <stdio.h>

#include "texts.h"

int main(void) {
    const char four[4] = {'f', 'o', 'u', 'r'};
    printf("NULL: %d, its rest: %d\n", text_is_there(NULL, 0), text_rest_is_there(NULL, 0, 0));
    printf("four: %d, its rest: %d\n", text_is_there(four, 4), text_rest_is_there(four, 4, 4));
    return 0;
}
