// Memory for an image is writable or executable by thread, all of it at once.

static void jit_write_mode(void) {
#if defined(__aarch64__)
    // A signal disposition is process-wide. Only the single-threaded helper startup
    // can borrow it; other callers make the ordinary uncaught switch.
    if (kovac_hosted_single_thread() && jit_retry(pthread_jit_write_protect_np, nanosleep)) return;
#endif
    pthread_jit_write_protect_np(0);
}

static bool kovac_hosted_writable(uint8_t *bytes, uint64_t size, uint64_t tail) {
    // The thread's JIT permission applies only to code. Data must be writable even in
    // execute mode, and constants must be protectable with mprotect.
    if (tail < size && mmap(bytes + tail, size - tail, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED) return false;
    jit_write_mode();
    return true;
}

static bool kovac_hosted_executable(uint8_t *code, uint64_t size) {
    pthread_jit_write_protect_np(1);
    if (size != 0) sys_icache_invalidate(code, size);
    return true;
}

void kovac_hosted_execute_mode(void) {
    pthread_jit_write_protect_np(1);
}
