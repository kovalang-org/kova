// `fs::Lock` on the real disk (`core/locks.h`): `LockFileEx` on one byte near the end of what a file can hold, so
// that others still read and write its content, which Windows would refuse them under a lock on it. A lock that Go's or Rust's
// programs take on the whole file conflicts with it. It is the open file's, so two opens in one process are two locks, and
// Windows lets go of it as the file is closed, however its program ended.
//
// A wait needs neither a helper nor another try: a stop ends the call itself. A directory's lock is on a stream of its own (`kova_open_dir_lock`).
#define KOVA_LOCK_BYTE ((uint64_t)INT64_MAX - 1)

static uint8_t kova_fslock_take(HANDLE h, bool shared, bool just_try, const struct kova_stop *stop, const char *at) {
    struct kova_overlapped o;
    uint8_t failure = kova_overlapped_start(&o, KOVA_LOCK_BYTE);
    if (failure != 0) return failure;
    const DWORD how = (shared ? 0u : LOCKFILE_EXCLUSIVE_LOCK) | (just_try ? LOCKFILE_FAIL_IMMEDIATELY : 0u);
    failure = kova_overlapped_end(h, &o, LockFileEx(h, how, 0, 1, 0, &o.call), stop, at);
    return just_try && o.e == ERROR_LOCK_VIOLATION ? KOVA_TIMED_OUT : failure;
}

static uint8_t kova_fslock_real(const struct kova_stop *stop, kova_string path, int32_t parent, uint8_t how, uint32_t mode, bool shared, int32_t *out, const char *at) {
    // A time limit that has passed still allows one try.
    const bool just_try = kova_stop_reason(stop) == KOVA_TIMED_OUT;
    const struct kova_open_result file = kova_open_until(just_try ? NULL : stop, path, parent, how, mode, at);
    if (file.fd < 0) return (uint8_t)-file.fd;
    const HANDLE h = kova_handle(file.fd);
    uint8_t failure = kova_fslock_take(h, shared, true, NULL, at);
    if (failure == KOVA_TIMED_OUT && !just_try) {
        kova_fslock_check_held(NULL, stop, file.dev, file.ino, shared, path, at);
        failure = kova_fslock_take(h, shared, false, stop, at);
    }
    if (failure != 0) {
        CloseHandle(h);
        return failure;
    }
    kova_word_lock_take(&kova_fslocks.lock);
    kova_fslock_add(NULL, file.dev, file.ino, file.fd, shared, path, at);
    kova_word_lock_drop(&kova_fslocks.lock);
    *out = file.fd;
    return 0;
}

KOVA_SYS uint8_t kova_real_file_lock(const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) {
    return kova_fslock_real(stop, path, -1, KOVA_OPEN_LOCK, mode, false, out, at);
}

// Before the close, so that it is free at once: Windows lets go of a closed file's locks only when it gets to it.
KOVA_SYS void kova_real_file_unlock(int32_t fd) {
    OVERLAPPED byte = {.Offset = (DWORD)KOVA_LOCK_BYTE, .OffsetHigh = (DWORD)(KOVA_LOCK_BYTE >> 32)};
    (void)UnlockFileEx(kova_handle(fd), 0, 1, 0, &byte);
}

KOVA_RT uint8_t kova_native_os_lock_entry(void *world, void *stop, int32_t parent, const kova_string *name, bool shared, bool create, int32_t *out, const char *at) {
    if (kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    if (world != NULL) return 4;
    return kova_fslock_real(stop, *name, parent, create ? KOVA_OPEN_CREATE_LOCK : KOVA_OPEN_ENTRY_LOCK, 0666, shared, out, at);
}
