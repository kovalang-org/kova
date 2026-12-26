// The hosted helper's files. No helper is started here: nothing loads an image into this process.

bool kova_host_report_valid(int32_t fd) {
    (void)fd;
    return false;
}

bool kova_host_report_map(int32_t fd) {
    (void)fd;
    return false;
}

void kova_host_report_set(uint8_t byte) {
    (void)byte;
}

void kova_host_report_loaded(uint64_t base) {
    (void)base;
}

void kova_host_report_close(void) {}

int64_t kova_host_image_size(int32_t fd) {
    (void)fd;
    return -1;
}
