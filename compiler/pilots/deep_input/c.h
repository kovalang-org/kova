#include <stddef.h>
#include <stdint.h>

typedef void (*walk_fn)(void *);
uintptr_t stack_anchor(void);
size_t stack_pages_since(uintptr_t anchor);
int walk_on_stack(size_t bytes, walk_fn walk, void *context);
