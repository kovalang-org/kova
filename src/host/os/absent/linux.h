// What only Linux has, on a system without it: no filter keeps a
// program from raising its core limit, and the C heap needs no pinning.
#include <errno.h>

void kovac_host_core_limit_filter(void) {}

void kovac_host_pin_malloc(void) {}

bool kovac_host_clone_range(int32_t dest, int32_t source, uint64_t start, uint64_t size) {
    (void)dest;
    (void)source;
    (void)start;
    (void)size;
    return false;
}

int32_t kovac_host_output_mode(int32_t file, int32_t dir) {
    (void)file;
    (void)dir;
    return -ENOSYS;
}

int32_t kovac_host_memory_file(const char *name) {
    (void)name;
    return -ENOSYS;
}

int32_t kovac_host_close_range(int32_t first, int32_t last) {
    (void)first;
    (void)last;
    return 1;
}

bool kovac_host_usage(bool children, int64_t *times, size_t times_len) {
    (void)children;
    (void)times;
    (void)times_len;
    return false;
}

void kovac_host_borrow(int32_t fd, size_t start, size_t end, kovac_store_reader read, void *state) {
    (void)fd; (void)start; (void)end; (void)read; (void)state;
}
