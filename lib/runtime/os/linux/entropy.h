// Linux's secure generator (`os/sys.h`).
KOVA_SYS const char *kova_sys_entropy_call(void) {
    return "getrandom";
}

KOVA_LIBC_3(entropy, ssize_t, getrandom, void *, size_t, unsigned int)

// Once seeded, Linux guarantees a full, uninterrupted read up to 256 bytes.
// Keep larger fills off the epoll worker: 256 B took 1.2 µs on a Ryzen 5 8600G,
// 4 KiB 11 µs and 1 MiB 2.7 ms. Ask for the whole remainder on the helper.
KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n) {
    bool direct = n <= 256;
    unsigned interrupted = 0;
    while (n != 0) {
        const ssize_t got = direct ? getrandom(p, n, GRND_NONBLOCK) : kova_entropy_getrandom(p, n, 0);
        if (got < 0) {
            const int error = errno;
            // A sandbox can return EINTR on every call. Retry transient signals,
            // but fail closed rather than spin indefinitely without progress.
            if (error == EINTR && ++interrupted < 64) continue;
            if (direct && error == EAGAIN) {
                direct = false; // Wait for seeding without blocking the epoll worker.
                continue;
            }
            return error != 0 ? error : EIO;
        }
        if (got == 0) return EIO;
        interrupted = 0;
        p += got;
        n -= (size_t)got;
    }
    return 0;
}
