// Functions that read through pointers: to C strings, numbers and `void`.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define GREETING "hello"

static inline size_t length(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static inline size_t bytes_of(const uint8_t *s) { return s ? 1 : 0; }
static inline int32_t first_or(const int32_t *p, int32_t d) { return p ? *p : d; }
static inline bool flag_of(const bool *b) { return b && *b; }
static inline int32_t peek(const void *p) { return p ? 1 : 0; }
static inline const char *name_of(int32_t k) { return k ? "one" : "zero"; }
static inline void *echo_address(void *p) { return p; }
