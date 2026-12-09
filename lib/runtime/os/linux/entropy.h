// Linux's secure generator (`os/sys.h`): `getrandom`, through the native helpers of the epoll
// backend as the other C library calls that may wait (`os/posix/io_syscalls.h`).
#define KOVA_SYS_ENTROPY_CALL "getrandom"

KOVA_LIBC_3(entropy, ssize_t, getrandom, void *, size_t, unsigned int)

// Neither a short read nor EINTR ends a fill. Zero progress is an I/O failure,
// even if errno is stale. The hash seed has its own policy (`core.h`).
KOVA_RT_INLINE int kova_secure_fill(uint8_t *p, size_t n) {
    for (size_t done = 0; done < n;) {
        const size_t k = n - done < 256 ? n - done : 256;
        const ssize_t got = kova_entropy_getrandom(p + done, k, 0);
        if (got < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        if (got == 0) return EIO;
        done += (size_t)got;
    }
    return 0;
}
