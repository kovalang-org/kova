// Only headers the compiler carries, which every target has.
#include <stddef.h>
#include <stdint.h>

// In a browser a `size_t` is an `unsigned long` of 32 bits, and a `uint32_t` an `unsigned int`.
static inline size_t grow(size_t n) { return n + 1; }
uint32_t twice(uint32_t n);
static inline uint64_t wide(uint64_t n) { return n; }

typedef size_t (*measure_fn)(const char *text, size_t len, uint32_t *out);
static inline size_t measure(measure_fn f, const char *text, size_t len, uint32_t *out) { return f(text, len, out); }

typedef void (*fill_fn)(uint32_t *items, size_t count);
static inline void fill(fill_fn f, uint32_t *items, size_t count) { f(items, count); }

struct exact { char tag; long double value; };
static inline void exact_set(struct exact *e, double n) { e->value = n; }
static inline double exact_half(const struct exact *e) { return (double)(e->value / 2); }

typedef uint32_t (*step_fn)(uint32_t n);
static inline _Bool is_twice(step_fn f) { return f == twice; }
