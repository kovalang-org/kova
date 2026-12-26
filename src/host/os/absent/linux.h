// What only Linux has, on a system without it: no filter keeps a
// program from raising its core limit, and the C heap needs no pinning.
#include <errno.h>

void kova_host_core_limit_filter(void) {}

void kova_host_pin_malloc(void) {}

int32_t kova_host_memory_file(const char *name) {
    (void)name;
    return -ENOSYS;
}

int32_t kova_host_close_range(int32_t first, int32_t last) {
    (void)first;
    (void)last;
    return 1;
}

bool kova_host_usage(bool children, int64_t *times, size_t times_len) {
    (void)children;
    (void)times;
    (void)times_len;
    return false;
}

size_t kova_host_load_size(void) { return 0; }

bool kova_host_load(uint64_t *out, size_t len) {
    (void)out;
    (void)len;
    return false;
}
