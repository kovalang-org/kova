#include <stddef.h>

size_t on_worker(size_t (*run)(size_t), size_t depth);
