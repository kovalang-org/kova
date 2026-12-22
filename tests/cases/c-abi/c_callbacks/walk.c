#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

#include "c.h"

void each(const int *xs, size_t n, visit_fn visit, void *ctx) {
    for (size_t i = 0; i < n; i++) visit(ctx, xs[i]);
}

int fire(const struct handler *h, int code) {
    return h->on_event == NULL ? -1 : h->on_event(h->ctx, code);
}

// 1 for a transient, 2 for a static, else 3, once it has called `d` on a copy of `text`.
int keep(const char *text, destructor d) {
    if (d == KEEP_TRANSIENT) return 1;
    if (d == KEEP_STATIC) return 2;
    char *copy = malloc(strlen(text) + 1);
    strcpy(copy, text);
    d(copy);
    return 3;
}

int set_option(int option, ...) {
    va_list ap;
    va_start(ap, option);
    int done = 0;
    if (option == 1) {
        visit_fn visit = va_arg(ap, visit_fn);
        void *ctx = va_arg(ap, void *);
        visit(ctx, 7);
        done = 1;
    }
    va_end(ap);
    return done;
}

int borrowed_at(visit_fn visit, void *ctx, const void *at) {
    visit(ctx, 0);
    return ctx == at;
}

tally each_tally(const int *xs, size_t n, visit_fn visit, void *ctx) {
    each(xs, n, visit, ctx);
    tally t = {(int)n, ctx};
    return t;
}

wide_tally sum_of(int64_t (*step)(int64_t), int64_t (*last)(int64_t), int64_t n) {
    wide_tally t = {n, step(0), last(n), 0};
    for (int64_t i = 0; i < n; i++) t.sum += step(i);
    return t;
}
