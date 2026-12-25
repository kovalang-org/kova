// What only Linux has, on a system without it: no orphan reaches this process, no filter keeps a
// program from raising its core limit, and the C heap needs no pinning.
#include <errno.h>

bool kova_host_subreaper(void) {
    return true;
}

int64_t kova_host_adopted(int32_t leader, int32_t *out, size_t out_len) {
    (void)leader;
    (void)out;
    (void)out_len;
    return 0;
}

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
