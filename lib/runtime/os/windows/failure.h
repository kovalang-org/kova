// Failures (`os/sys.h`) on Windows, where one is a `GetLastError()`.

// Where Windows has several numbers for what POSIX has one, as a missing folder on the way to a file,
// each gives the same code. A file another program holds open is `PermissionDenied`, as one it may not
// touch is: Windows itself often answers 5 for both. A call that knows more than its number, as that the
// path is a directory's, which is 5 too, says so itself and doesn't ask here.
KOVA_SYS uint8_t kova_os_failure(kova_sys_error e) {
    switch (e) {
    case ERROR_DIR_NOT_EMPTY:
        return 16;
    case ERROR_DISK_FULL:
    case ERROR_HANDLE_DISK_FULL:
    case ERROR_DISK_QUOTA_EXCEEDED:
    case ERROR_FILE_TOO_LARGE:
        return 1;
    case ERROR_INVALID_HANDLE:
        return 2;
    case ERROR_CRC:
    case ERROR_SECTOR_NOT_FOUND:
    case ERROR_WRITE_FAULT:
    case ERROR_READ_FAULT:
    case ERROR_GEN_FAILURE:
    case ERROR_IO_DEVICE:
        return 3;
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
    case ERROR_INVALID_DRIVE:
    case ERROR_BAD_NETPATH:
    case ERROR_BAD_NET_NAME:
        return 5;
    case ERROR_ACCESS_DENIED:
    case ERROR_SHARING_VIOLATION:
    case ERROR_LOCK_VIOLATION:
    case ERROR_DELETE_PENDING:
    case ERROR_USER_MAPPED_FILE:
    case ERROR_PRIVILEGE_NOT_HELD:
        return 6;
    case ERROR_FILE_EXISTS:
    case ERROR_ALREADY_EXISTS:
        return 7;
    case ERROR_DIRECTORY_NOT_SUPPORTED:
        return 8;
    case ERROR_DIRECTORY:
        return 9;
    default:
        return 4;
    }
}

KOVA_SYS struct kova_sys_c_error kova_sys_c_error(void) {
    const DWORD os = GetLastError(); // first: the C library's call for `errno` may change it
    return (struct kova_sys_c_error){errno, os};
}

KOVA_SYS void kova_sys_c_error_restore(struct kova_sys_c_error e) {
    errno = e.c;
    SetLastError(e.os);
}
