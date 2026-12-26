// An image's memory.

uint64_t kovac_hosted_page_size(void) {
    return (uint64_t)sysconf(_SC_PAGESIZE);
}

uint64_t kovac_hosted_map(uint64_t size, uint64_t alignment, uint64_t tail, int32_t *err) {
    const uint64_t page = kovac_hosted_page_size();
    // Include zero fill and alignment slack, not just the bytes sent over exec.
    const uint64_t slack = alignment - page;
    if (size > UINT64_MAX - slack || size + slack > (uint64_t)1 << 30) {
        *err = 1;
        return 0;
    }
    const size_t length = (size_t)(size + slack);
    uint8_t *bytes = mmap(NULL, length, KOVA_HOSTED_MAP_PROT, KOVA_HOSTED_MAP_FLAGS, -1, 0);
    if (bytes == MAP_FAILED) {
        *err = errno == ENOMEM ? 2 : 1;
        return 0;
    }
    const uintptr_t skip = (0 - (uintptr_t)bytes) & (alignment - 1);
    if (skip != 0) munmap(bytes, skip);
    if (skip + size < length) munmap(bytes + skip + size, length - skip - size);
    bytes += skip;
    if (!kovac_hosted_writable(bytes, size, tail)) {
        munmap(bytes, size);
        *err = 1;
        return 0;
    }
    return (uint64_t)(uintptr_t)bytes;
}

bool kovac_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                          uint64_t constants_size) {
    uint8_t *start = (uint8_t *)(uintptr_t)base;
    if (!kovac_hosted_executable(start + code_offset, code_size)) return false;
    if (constants_size != 0 && mprotect(start + constants_offset, constants_size, PROT_READ) != 0) return false;
    return true;
}

void kovac_hosted_unmap(uint64_t base, uint64_t size) {
    kovac_hosted_execute_mode();
    munmap((void *)(uintptr_t)base, size);
}
