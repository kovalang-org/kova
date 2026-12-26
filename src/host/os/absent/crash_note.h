// No system but macOS tells a parent where its child crashed.

bool kovac_host_note_crashes(void) {
    return false;
}

uint64_t kovac_host_crash_mark(void) {
    return 0;
}

size_t kovac_host_crash_note(uint64_t *from, int32_t pid, uint8_t *out, size_t out_len) {
    (void)from;
    (void)pid;
    (void)out;
    (void)out_len;
    return 0;
}

size_t kovac_host_shared_code(uint64_t at, uint8_t *out, size_t out_len) {
    (void)at;
    (void)out;
    (void)out_len;
    return 0;
}
