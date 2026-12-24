#include <stddef.h>
#include <stdint.h>

// As SQLite declares a function's arguments: a run of pointers to a type only C knows.
typedef struct value value;
struct value {
    int number;
};
static inline int value_int(value *v) { return v->number; }

typedef struct context {
    int result;
} context;
static inline void result_int(context *ctx, int n) { ctx->result = n; }

typedef void (*step)(context *, int, value **);
static inline int run_step(step f) {
    value a = {40}, b = {2};
    value *args[] = {&a, &b, NULL};
    context ctx = {0};
    f(&ctx, 3, args);
    return ctx.result;
}

static inline void open_value(value **out) {
    static value only = {17};
    *out = &only;
}

// An address C keeps between calls.
static uint8_t *kept;
static inline void keep(uint8_t *p) { kept = p; }
static inline void add_to_kept(size_t i, uint8_t n) { kept[i] += n; }

static inline void fill(uint8_t *p, size_t len, uint8_t n) {
    for (size_t i = 0; i < len; i++) p[i] = n;
}
static inline void set_word(uint32_t *p, uint32_t n) { *p = n; }
