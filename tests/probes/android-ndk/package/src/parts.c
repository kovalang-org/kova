#include "../c.h"

static _Thread_local int64_t calls;

wide wide_twice(wide w) { w.value *= 2; return w; }
double wide_half(wide w) { return (double)(w.value / 2); }
pair pair_swap(pair p) { return (pair){p.tag + 1, -p.ratio}; }
int64_t total(int32_t count, ...) { return ++calls + count; }
