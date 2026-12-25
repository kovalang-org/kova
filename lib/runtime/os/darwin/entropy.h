// macOS's secure generator (`os/sys.h`): `getentropy`, at most 256 bytes a call.
KOVA_SYS const char *kova_sys_entropy_call(void) {
    return "getentropy";
}

KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n) {
    for (size_t done = 0; done < n;) {
        const size_t k = n - done < 256 ? n - done : 256;
        if (getentropy(p + done, k) != 0) {
            if (errno == EINTR) continue;
            return errno != 0 ? errno : EIO;
        }
        done += k;
    }
    return 0;
}
