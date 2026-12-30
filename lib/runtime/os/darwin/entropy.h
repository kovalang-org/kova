// CommonCrypto returns a status, not errno. Report a failed draw as a device error.
KOVA_SYS const char *kova_sys_entropy_call(void) {
    return "CCRandomGenerateBytes";
}

KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n) {
    if (n == 0) return 0;
    return CCRandomGenerateBytes(p, n) == kCCSuccess ? 0 : EIO;
}
