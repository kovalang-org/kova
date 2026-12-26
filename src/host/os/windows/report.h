// The hosted helper's files. No helper is started here: nothing loads an image into this process.

bool kovac_host_report_valid(int32_t fd) {
    (void)fd;
    return false;
}

bool kovac_host_report_map(int32_t fd) {
    (void)fd;
    return false;
}

void kovac_host_report_set(uint8_t byte) {
    (void)byte;
}

void kovac_host_report_loaded(uint64_t base) {
    (void)base;
}

void kovac_host_report_close(void) {}

int64_t kovac_host_image_size(int32_t fd) {
    (void)fd;
    return -1;
}
