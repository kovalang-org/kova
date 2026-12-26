// Memory for an image is writable or executable, by page.

static bool kovac_hosted_writable(uint8_t *bytes, uint64_t size, uint64_t tail) {
    (void)bytes;
    (void)size;
    (void)tail;
    return true;
}

static bool kovac_hosted_executable(uint8_t *code, uint64_t size) {
    if (size == 0) return true;
#if defined(__aarch64__)
    __builtin___clear_cache((char *)code, (char *)code + size);
#endif
    return mprotect(code, size, PROT_READ | PROT_EXEC) == 0;
}

void kovac_hosted_execute_mode(void) {}
