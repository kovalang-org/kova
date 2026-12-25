// ---- the hosted helper's files ----

static volatile uint8_t *kova_host_report;

bool kova_host_report_map(int32_t fd) {
    void *at = mmap(NULL, KOVA_HOST_REPORT_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (at == MAP_FAILED) return false;
    close(fd);
    kova_host_report = at;
    return true;
}

void kova_host_report_set(uint8_t byte) {
    if (kova_host_report != NULL) kova_host_report[0] = byte;
}

void kova_host_report_close(void) {
    if (kova_host_report == NULL) return;
    munmap((void *)kova_host_report, KOVA_HOST_REPORT_SIZE);
    kova_host_report = NULL;
}
