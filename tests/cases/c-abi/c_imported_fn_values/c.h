#include <stddef.h>
#include <stdint.h>

typedef uint32_t word;
typedef word (*twice_fn)(word);
word twice(word n);
static inline _Bool is_twice(twice_fn f) { return f == twice; }

typedef word (*apply_fn)(twice_fn, word);
word apply(twice_fn f, word n);
static inline _Bool is_apply(apply_fn f) { return f == apply; }

typedef void (*set_fn)(word *);
void set(word *n);
static inline _Bool is_set(set_fn f) { return f == set; }

static inline uint32_t first_byte(const char *text, size_t len) {
    return len ? (unsigned char)text[0] : 0;
}

typedef uint32_t (*text_fn)(const char *, size_t);
static inline text_fn get_first_byte(void) { return first_byte; }

struct counter { uint32_t n; };
static inline void bump(struct counter *p) { p->n += 3; }

uint32_t run_text(const char *text, size_t len, text_fn f);

typedef long long wide_word;
typedef wide_word (*wide_fn)(wide_word);
typedef long long (*wide_again_fn)(long long);
typedef long (*long_fn)(long);
static inline wide_word wide_add(wide_word n) { return n + 3; }
static inline wide_fn get_wide(void) { return wide_add; }
static inline long_fn get_long(void) { return 0; }
static inline int64_t apply_wide(wide_fn f, int64_t n) { return f(n); }
unsigned long long unsigned_wide_add(unsigned long long n);

typedef long double (*convert_fn)(long double);
typedef long double (*other_fn)(long double);
struct converters { convert_fn first, second; };
static inline convert_fn no_converter(void) { return 0; }
