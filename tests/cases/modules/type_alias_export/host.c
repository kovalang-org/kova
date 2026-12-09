#include "alias_export.h"

int main(void) {
    Point shifted = shift((Point){4});
    return shifted.x == 5 ? 0 : 1;
}
