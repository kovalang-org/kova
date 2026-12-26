// ---- the hosted helper's files ----

static volatile uint8_t *kovac_host_report;

bool kovac_host_report_map(int32_t fd) {
    void *at = mmap(NULL, KOVA_HOST_REPORT_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (at == MAP_FAILED) return false;
    close(fd);
    kovac_host_report = at;
    return true;
}

void kovac_host_report_set(uint8_t byte) {
    if (kovac_host_report != NULL) kovac_host_report[0] = byte;
}

void kovac_host_report_close(void) {
    if (kovac_host_report == NULL) return;
    munmap((void *)kovac_host_report, KOVA_HOST_REPORT_SIZE);
    kovac_host_report = NULL;
}
