// Failures as the C library's numbers, and an open that gives one.

// The C library's number for a failure of Windows': its own where that says more than the runtime's
// code, by which programs know failures.
KOVA_SYS int32_t kovac_host_errno_of(DWORD e) {
    switch (e) {
    case ERROR_NOT_SAME_DEVICE:
        return EXDEV;
    case ERROR_WRITE_PROTECT:
        return EROFS;
    case ERROR_TOO_MANY_OPEN_FILES:
        return EMFILE;
    case ERROR_NOT_ENOUGH_MEMORY:
    case ERROR_OUTOFMEMORY:
    case ERROR_COMMITMENT_LIMIT:
        return ENOMEM;
    case ERROR_FILENAME_EXCED_RANGE:
        return ENAMETOOLONG;
    case ERROR_TOO_MANY_LINKS:
        return EMLINK;
    case ERROR_CANT_RESOLVE_FILENAME:
        return ELOOP;
    case ERROR_NOT_SUPPORTED:
    case ERROR_INVALID_FUNCTION:
        return ENOTSUP;
    case ERROR_INVALID_NAME:
    case ERROR_INVALID_PARAMETER:
        return EINVAL;
    default:
        break;
    }
    static const int32_t codes[] = {[1] = ENOSPC, [2] = EBADF, [3] = EIO, [5] = ENOENT, [6] = EACCES, [7] = EEXIST,
                                    [8] = EISDIR, [9] = ENOTDIR, [16] = ENOTEMPTY};
    const uint8_t code = kova_os_failure((kova_sys_error)e);
    return code < sizeof codes / sizeof *codes && codes[code] != 0 ? codes[code] : EOTHER;
}

// The same of the runtime's own code. One that isn't known is of a path that names nothing here.
KOVA_SYS int32_t kovac_host_errno_code_of(uint8_t failure) {
    static const DWORD known[] = {[1] = ERROR_DISK_FULL, [2] = ERROR_INVALID_HANDLE, [3] = ERROR_IO_DEVICE, [5] = ERROR_FILE_NOT_FOUND,
                                  [6] = ERROR_ACCESS_DENIED, [7] = ERROR_FILE_EXISTS, [8] = ERROR_DIRECTORY_NOT_SUPPORTED,
                                  [9] = ERROR_DIRECTORY, [16] = ERROR_DIR_NOT_EMPTY};
    if (failure == 0) return 0;
    return failure < sizeof known / sizeof *known && known[failure] != 0 ? kovac_host_errno_of(known[failure]) : EINVAL;
}

KOVA_SYS int32_t kovac_host_errno_last(void) {
    return kovac_host_errno_of(GetLastError());
}

KOVA_SYS int32_t kovac_host_errno_status(NTSTATUS s) {
    if (NT_SUCCESS(s)) return 0;
    if (s == KOVA_STATUS_LINK_MET) return ELOOP;
    const uint8_t code = kova_status_failure(s);
    return code == 4 ? kovac_host_errno_of(RtlNtStatusToDosError(s)) : kovac_host_errno_code_of(code);
}

// Of a call that took the path `p`.
KOVA_SYS int32_t kovac_host_errno_path(NTSTATUS s, const struct kova_path *p) {
    return kova_path_failure(s, p) == 9 ? ENOTDIR : kovac_host_errno_status(s);
}

// `path`'s bytes as a path of Windows', by `free`; NULL with an errno.
KOVA_SYS struct kova_path *kovac_host_path(const uint8_t *path, size_t path_len, int32_t *err) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new((kova_string){path, path_len, 0}, &failure, "kova");
    *err = kovac_host_errno_code_of(failure);
    return p;
}

// Opens the path or, with a directory in `parent` (not -1), the one name in it: its handle, or NULL with an errno. A name
// in a directory is never followed where it is a link.
KOVA_SYS HANDLE kovac_host_open(int32_t parent, const char *name, struct kova_opening o, int32_t *err) {
    const kova_string text = KOVA_STRING(name, strlen(name));
    uint8_t failure = 4;
    struct kova_path *const p = parent < 0 ? kova_path_new(text, &failure, "kova") : kova_entry_new(text, "kova");
    if (p == NULL) {
        *err = kovac_host_errno_code_of(failure);
        return NULL;
    }
    HANDLE h;
    o.in = parent < 0 ? NULL : kova_handle(parent);
    if (parent >= 0 && o.links == KOVA_LINKS_FOLLOWED) o.links = KOVA_LINK_REFUSED;
    const NTSTATUS s = kova_path_open(&h, p, p->units, o);
    *err = parent < 0 && !NT_SUCCESS(s) ? kovac_host_errno_path(s, p) : kovac_host_errno_status(s);
    free(p);
    return NT_SUCCESS(s) ? h : NULL;
}

KOVA_SYS int32_t kovac_host_fd(HANDLE h, int32_t err) {
    return h == NULL ? -err : (int32_t)(intptr_t)h;
}
