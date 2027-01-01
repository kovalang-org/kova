// Windows' small subjects of `os/sys.h`: the wakeup's panic, random bytes, the locale, start-up.

#if defined(__aarch64__)
KOVA_SYS unsigned kova_sys_arm_features(void) {
    unsigned mask = 0;
    if (IsProcessorFeaturePresent(PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE)) mask |= 1u << 7;
    if (IsProcessorFeaturePresent(PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE)) mask |= (1u << 3) | (1u << 4) | (1u << 6);
    return mask;
}
#endif

__attribute__((noreturn, cold, noinline)) static void kova_wakeup_gone(void) {
    kova_panic("a handle that the runtime waits on is gone: C code closed it", NULL);
}

// In `bcryptprimitives.dll`, which every process has that asks Windows for random bytes.
BOOL WINAPI ProcessPrng(PBYTE data, SIZE_T size);

// It never fails: where Windows can't make random bytes, it ends the process.
KOVA_SYS kova_sys_error kova_sys_entropy(uint8_t *p, size_t n) {
    (void)ProcessPrng(p, n);
    return 0;
}

KOVA_SYS const char *kova_sys_entropy_call(void) {
    return "ProcessPrng";
}

// Each thread has a `localeconv` of its own here.
KOVA_SYS const char *kova_sys_decimal_point(void) {
    return localeconv()->decimal_point;
}

// Has Windows tell this program of Ctrl-C and the like (`os/windows/signal.h`).
static void kova_signals_start(void);

// No window that asks for a disk or a network drive: the call fails instead. A test's crash also ends it
// at once, with neither a window nor a report to wait for. Children inherit both. The console needs no
// set-up, as it is written to in UTF-16 (`os/windows/console.h`): its code page outlives the program and
// is every other's there too.
KOVA_SYS size_t kova_sys_start(bool testing) {
    (void)SetErrorMode(GetErrorMode() | SEM_FAILCRITICALERRORS | (testing ? SEM_NOGPFAULTERRORBOX : 0u));
    kova_signals_start();
    return kova_sys_stack().size;
}
