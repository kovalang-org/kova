// The C this library calls: `qsort`, and its own comparator, by its C name, as `qsort`
// calls it.
#include <stdlib.h>

int order_compare(const void *a, const void *b);
