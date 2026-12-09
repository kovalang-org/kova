#include "c.h"

void each(const int *xs, size_t n, visit_fn visit, void *ctx) {
    for (size_t i = 0; i < n; i++) visit(ctx, xs[i]);
}

int borrowed_at(visit_fn visit, void *ctx, const void *at) {
    visit(ctx, 0);
    return ctx == at;
}
