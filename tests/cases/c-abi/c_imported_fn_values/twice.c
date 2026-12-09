#include "c.h"

word twice(word n) { return n * 2; }
word apply(twice_fn f, word n) { return f(n); }
void set(word *n) { *n = 7; }
uint32_t run_text(const char *text, size_t len, text_fn f) { return f(text, len); }

unsigned long long unsigned_wide_add(unsigned long long n) { return n + 3; }
