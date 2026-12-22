#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

typedef void (*visit_fn)(void *ctx, int value);
void each(const int *xs, size_t n, visit_fn visit, void *ctx);
void each_read(const int *xs, size_t n, void (*visit)(const void *ctx, int value), const void *ctx);

struct handler {
    int (*on_event)(void *ctx, int code);
    void *ctx;
};

int set_option(int option, ...);

typedef struct { int calls; void *ctx; } tally;
tally each_tally(const int *xs, size_t n, visit_fn visit, void *ctx);
