#include "c.h"

void increment(struct flex *p) { ++p->n; }
struct one one_step(struct one v) { ++v.tail[0]; return v; }
