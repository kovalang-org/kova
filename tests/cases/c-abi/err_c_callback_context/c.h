#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

void visit_once(void *ctx, void (*visit)(void *, int64_t), int64_t n);
void visit_pair(void *ctx, void (*visit)(const void *, void *));
void inspect(const void *ctx, void (*read)(const void *));
void each_item(const void *data, size_t n, void (*visit)(void *, int64_t), void *ctx);
void sort_with(void *xs, size_t n, size_t size, int (*compare)(const void *, const void *, void *), void *ctx);
void decode(const void *data, size_t n, void (*visit)(const void *, void *), void *ctx);
void sort_first(void *xs, size_t n, size_t size, void *ctx, int (*compare)(void *, const void *, const void *));
void visit_both(void *left, void (*first)(void *, int64_t), void *right, void (*second)(void *, int64_t));
