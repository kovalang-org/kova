#include <stddef.h>
#include <stdint.h>

typedef int32_t (*add_a)(int32_t left, int32_t right);
typedef int (*add_b)(int, int);
typedef void (*with_a)(add_a);
typedef void (*with_b)(add_b);
typedef size_t (*size_fn)(void *ctx, const uint8_t *data, size_t len);

static inline int32_t add(int32_t a, int32_t b) { return a + b; }
static inline add_a get_add(void) { return add; }
static inline int call_add(add_b f, int a, int b) { return f(a, b); }
static inline size_t count(void *ctx, const uint8_t *data, size_t len) { (void)ctx; (void)data; return len; }
static inline size_fn get_size(void) { return count; }
