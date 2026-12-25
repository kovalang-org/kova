// Failures (`os/sys.h`) on POSIX systems, where one is an `errno`.
#include <errno.h>

KOVA_SYS uint8_t kova_os_failure(kova_sys_error e) {
    switch (e) {
    case ENOTEMPTY:
        return 16;
    case ENOSPC:
    case EDQUOT:
    case EFBIG:
        return 1;
    case EBADF:
        return 2;
    case EIO:
        return 3;
    case ENOENT:
        return 5;
    case EACCES:
    case EPERM:
        return 6;
    case EEXIST:
        return 7;
    case EISDIR:
        return 8;
    case ENOTDIR:
        return 9;
    default:
        return 4;
    }
}

// ThreadSanitizer isn't told of these two accesses: macOS keeps `errno` in the thread's own block
// and gives an ended thread's block to a new one, in an order it doesn't see, so it would report
// the two threads' own `errno`s as one that they race on.
__attribute__((no_sanitize("thread"))) KOVA_SYS struct kova_sys_c_error kova_sys_c_error(void) {
    return (struct kova_sys_c_error){errno, 0};
}

__attribute__((no_sanitize("thread"))) KOVA_SYS void kova_sys_c_error_restore(struct kova_sys_c_error e) {
    errno = e.c;
}
