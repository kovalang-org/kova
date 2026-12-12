#include <stddef.h>
#include <stdint.h>

typedef int32_t (*errs_put_fn)(const char *path, size_t path_len);
static inline int32_t call_put(errs_put_fn f) { return f("x", 1); }
// The library's own export, which C calls by name.
int32_t errs_put(const char *path, size_t path_len);
