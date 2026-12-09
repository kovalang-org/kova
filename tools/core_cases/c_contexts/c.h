#include <stddef.h>
#include <stdlib.h>

// A callback and the context C hands back to it.
typedef void (*visit_fn)(void *ctx, int value);
void each(const int *xs, size_t n, visit_fn visit, void *ctx);
// Whether the context C was given is the address `at`.
int borrowed_at(visit_fn visit, void *ctx, const void *at);
