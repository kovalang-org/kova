#include <stddef.h>
#include <stdint.h>

typedef void (*fill_fn)(void *ctx, const uint8_t *data, size_t len);
// Two C writes alike: one type.
typedef void (*fill_again_fn)(void *, const uint8_t *, size_t);
typedef void (*log_fn)(const char *format, ...);
// A `const` pointer with no length, which no raw pointer here says.
typedef int (*compare_fn)(const void *a, const void *b);
// C's `char` behind a pointer: a different callback signature.
typedef void (*text_fn)(void *ctx, const char *data, size_t len);

static inline void takes_text(text_fn f) { (void)f; }

// Named imports taken as function pointer values.
void each_text(text_fn f, void *ctx);
typedef int (*name_fn)(const char *name);
int each_name(name_fn);

typedef void (*push_text_fn)(text_fn);
void register_text(push_text_fn push);

typedef fill_fn (*get_fill_fn)(void);
text_fn get_text(void);

typedef long long wide_word;
typedef wide_word (*wide_fn)(wide_word);
static inline void takes_wide(wide_fn f) { (void)f; }
static inline void takes_wide_pointer(long long *p) { (void)p; }
typedef void (*wide_pointer_fn)(long long *);
void takes_pointer_callback(wide_pointer_fn f);
typedef void (*push_wide_fn)(wide_fn);
void register_wide(push_wide_fn f);
wide_fn get_wide(void);
typedef long (*long_fn)(long);
typedef long_fn (*long_get_fn)(void);
