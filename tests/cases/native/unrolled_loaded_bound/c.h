#include <stddef.h>
#include <stdint.h>

int observe_stores(void (*run)(uint32_t *, uint32_t *, size_t, uint32_t), size_t n, size_t fail_at);
