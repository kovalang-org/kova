#include "c.h"

int read_direct(struct direct x) { return x.tag; }
struct outer make_outer(void) { return (struct outer){ .tag = 42 }; }
int read_shifted(struct shifted x) { return x.tag; }
void step_at(struct direct *x) { x->tag++; }

struct plain step_plain(struct plain x) { x.n++; return x; }
struct nested step_nested(struct nested x) { x.w.n++; return x; }
struct wrapper step_wrapper(struct wrapper x) { x.values[0].n ^= 1; return x; }
struct large step_large(struct large x) { x.x.tag++; return x; }
int read_wrapper(struct wrapper x) { return x.values[0].n; }
int read_array(struct array x) { return x.items[1].n; }
struct pair step_pair(struct pair x) { x.second.n += x.first.n; return x; }
