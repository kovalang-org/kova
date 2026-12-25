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
    case ERROR_WRITE_PROTECT:
    case ERROR_UNTRUSTED_MOUNT_POINT:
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

// The same for what the calls under Windows' own answer, which tell apart what `GetLastError()` folds into 5.
#define KOVA_STATUS_ACCESS_DENIED ((NTSTATUS)0xc0000022)
#define KOVA_STATUS_NAME_NOT_FOUND ((NTSTATUS)0xc0000034)
#define KOVA_STATUS_NAME_COLLISION ((NTSTATUS)0xc0000035)
#define KOVA_STATUS_PATH_NOT_FOUND ((NTSTATUS)0xc000003a)
#define KOVA_STATUS_FILE_IS_A_DIRECTORY ((NTSTATUS)0xc00000ba)
#define KOVA_STATUS_DIRECTORY_NOT_EMPTY ((NTSTATUS)0xc0000101)
#define KOVA_STATUS_NOT_A_DIRECTORY ((NTSTATUS)0xc0000103)
#define KOVA_STATUS_NOT_SAME_DEVICE ((NTSTATUS)0xc00000d4)
#define KOVA_STATUS_LINK_MET ((NTSTATUS)0xc000050b) // `STATUS_REPARSE_POINT_ENCOUNTERED`, by `OBJ_DONT_REPARSE`
// `STATUS_UNTRUSTED_MOUNT_POINT`: Windows lets a process that asked for it, and those it starts, as OpenSSH's server does,
// follow no junction that a user without an administrator's rights made.
#define KOVA_STATUS_LINK_DENIED ((NTSTATUS)0xc00004bc)
static uint8_t kova_status_failure(NTSTATUS s) {
    switch (s) {
    case KOVA_STATUS_FILE_IS_A_DIRECTORY:
        return 8;
    case KOVA_STATUS_NOT_A_DIRECTORY:
        return 9;
    case KOVA_STATUS_LINK_MET:
        return 4;
    default:
        return kova_os_failure((kova_sys_error)RtlNtStatusToDosError(s));
    }
}

// Whether a file system, or the server of a share, doesn't know the call, or this form of it: FAT and exFAT know
// neither a removal nor a rename as POSIX has them.
static bool kova_status_unknown(NTSTATUS s) {
    switch ((uint32_t)s) {
    case 0xc0000002: // `STATUS_NOT_IMPLEMENTED`
    case 0xc0000003: // `STATUS_INVALID_INFO_CLASS`
    case 0xc000000d: // `STATUS_INVALID_PARAMETER`
    case 0xc0000010: // `STATUS_INVALID_DEVICE_REQUEST`
    case 0xc00000bb: // `STATUS_NOT_SUPPORTED`
        return true;
    default:
        return false;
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
