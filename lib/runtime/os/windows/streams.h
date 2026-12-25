// Reading and writing open files on Windows (`os/sys.h`, "Subjects an OS may lack"). Standard input and a terminal
// aren't here yet: each call on one is another failure, 4.
//
// Every call is overlapped: it says where in the file it reads or writes, so tasks that share a file for reads at offsets
// don't meet, and a stop can end it. It returns only once Windows is done with the caller's bytes: a stop asks Windows to
// give the call up, and then waits for its end. If the call was done first, that is the result.

static bool kova_file_open(int32_t fd) {
    return fd >= 3; // below are the standard streams, which are no handles
}

struct kova_overlapped {
    OVERLAPPED call;
    kova_sys_error e; // Windows' failure
    DWORD done; // the bytes
};

static uint8_t kova_overlapped_start(struct kova_overlapped *o, uint64_t offset) {
    *o = (struct kova_overlapped){.call = {.Offset = (DWORD)offset, .OffsetHigh = (DWORD)(offset >> 32), .hEvent = CreateEventW(NULL, TRUE, FALSE, NULL)}};
    return o->call.hEvent != NULL ? 0 : kova_os_failure((kova_sys_error)GetLastError());
}

// The end of the call on `h` that was just made and gave `made`: 0 with the bytes, the reason of `stop`, or the failure.
static uint8_t kova_overlapped_end(HANDLE h, struct kova_overlapped *o, BOOL made, const struct kova_stop *stop, const char *at) {
    int stopped = 0;
    o->e = made ? 0 : (kova_sys_error)GetLastError();
    if (o->e == ERROR_IO_PENDING) {
        const struct kova_sys_ready done = {o->call.hEvent};
        while (stop != NULL && stopped == 0 && WaitForSingleObject(o->call.hEvent, 0) != WAIT_OBJECT_0) stopped = kova_wait_on(&done, 1, stop, at);
        if (stopped != 0) (void)CancelIoEx(h, &o->call);
        o->e = 0;
    }
    if (o->e == 0 && !GetOverlappedResult(h, &o->call, &o->done, TRUE)) o->e = (kova_sys_error)GetLastError();
    CloseHandle(o->call.hEvent);
    return o->e == 0 ? 0 : stopped != 0 && o->e == ERROR_OPERATION_ABORTED ? (uint8_t)stopped : kova_os_failure(o->e);
}

#define KOVA_CALL_MAX ((size_t)1 << 30)

// At most `count` bytes from `offset` on, which a pipe or a device doesn't look at: how many, 0 at the end, or the
// failure, negative.
static int64_t kova_read_at(int32_t fd, uint64_t offset, uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    struct kova_overlapped o;
    uint8_t failure = kova_overlapped_start(&o, offset);
    if (failure != 0) return -(int64_t)failure;
    const HANDLE h = kova_handle(fd);
    failure = kova_overlapped_end(h, &o, ReadFile(h, items, (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX), NULL, &o.call), stop, at);
    if (failure == 0) return o.done;
    return o.e == ERROR_HANDLE_EOF || o.e == ERROR_BROKEN_PIPE ? 0 : -(int64_t)failure;
}

// All `count` bytes: how many were written before a failure into `*done`.
static uint8_t kova_write_at(int32_t fd, uint64_t offset, const uint8_t *items, size_t count, size_t *done, const struct kova_stop *stop, const char *at) {
    const HANDLE h = kova_handle(fd);
    for (*done = 0; *done < count;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        struct kova_overlapped o;
        uint8_t failure = kova_overlapped_start(&o, offset + *done);
        if (failure != 0) return failure;
        const size_t left = count - *done;
        failure = kova_overlapped_end(h, &o, WriteFile(h, items + *done, (DWORD)(left < KOVA_CALL_MAX ? left : KOVA_CALL_MAX), NULL, &o.call), stop, at);
        *done += o.done;
        if (failure != 0) return failure;
        if (o.done == 0) return 3;
    }
    return 0;
}

KOVA_SYS int64_t kova_real_file_read(const struct kova_stop *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) {
    (void)regular;
    if (!kova_file_open(fd)) return -4;
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return -(int64_t)stopped;
    if (count == 0) return 0; // Windows would wait for a pipe to have some
    uint64_t *const place = kova_place(fd);
    const int64_t n = kova_read_at(fd, *place, items, count, stop, at);
    if (n > 0) *place += (uint64_t)n;
    return n;
}

KOVA_SYS uint8_t kova_real_read_exact_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, uint8_t *items, size_t count, const char *at) {
    if (!kova_file_open(fd) || GetFileType(kova_handle(fd)) != FILE_TYPE_DISK) return 4;
    for (size_t done = 0; done < count;) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        if (done > INT64_MAX - offset) return 4;
        const int64_t n = kova_read_at(fd, offset + done, items + done, count - done, stop, at);
        if (n < 0) return (uint8_t)-n;
        if (n == 0) return KOVA_UNEXPECTED_EOF;
        done += (size_t)n;
    }
    return 0;
}

KOVA_SYS uint8_t kova_real_write_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, const uint8_t *items, size_t count) {
    size_t done;
    return kova_file_open(fd) ? kova_write_at(fd, offset, items, count, &done, stop, NULL) : 4;
}

// Windows refuses to cut a file short of what a mapping shows of it: 6.
KOVA_SYS uint8_t kova_real_set_size(const struct kova_stop *stop, int32_t fd, uint64_t size) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    if (!kova_file_open(fd)) return 4;
    const NTSTATUS s = kova_set_size(kova_handle(fd), size);
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

KOVA_SYS uint8_t kova_real_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    if (!kova_file_open(fd)) return 4;
    struct kova_facts f;
    const uint8_t failure = kova_facts(kova_handle(fd), &f);
    if (failure != 0) return failure;
    *kind = f.kind;
    *size = (uint64_t)f.all.EndOfFile.QuadPart;
    *mode = f.mode;
    *seconds = kova_time_from(f.all.LastWriteTime, nanos);
    return 0;
}

KOVA_SYS bool kova_real_is_tty(int32_t fd) {
    (void)fd;
    return false;
}

// The view keeps the file, not its name or a handle of it.
KOVA_SYS uint8_t kova_real_file_map(const struct kova_stop *stop, int32_t fd, struct kova_file_mapping *out) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    if (!kova_file_open(fd) || GetFileType(kova_handle(fd)) != FILE_TYPE_DISK) return 4;
    LARGE_INTEGER end;
    if (!GetFileSizeEx(kova_handle(fd), &end)) return kova_os_failure((kova_sys_error)GetLastError());
    const uint64_t size = (uint64_t)end.QuadPart;
    if (size > (uint64_t)PTRDIFF_MAX - 65535) return KOVA_READ_TOO_LARGE;
    if (size == 0) return 0;
    const HANDLE map = CreateFileMappingW(kova_handle(fd), NULL, PAGE_READONLY, (DWORD)(size >> 32), (DWORD)size, NULL);
    void *const at = map == NULL ? NULL : MapViewOfFile(map, FILE_MAP_READ, 0, 0, (size_t)size);
    const kova_sys_error e = at == NULL ? (kova_sys_error)GetLastError() : 0;
    if (map != NULL) CloseHandle(map);
    if (at == NULL) return kova_os_failure(e);
    *out = (struct kova_file_mapping){{at, (size_t)size}, NULL};
    return 0;
}

KOVA_SYS void kova_real_file_unmap(const struct kova_native_bytes *bytes) {
    (void)UnmapViewOfFile(bytes->items);
}

KOVA_SYS void kova_real_close(int32_t file) {
    CloseHandle(kova_handle(file));
}

KOVA_RT uint8_t kova_os_read_all(void *stop, int32_t *fd, uint8_t read_kind, size_t limit, kova_string *out, const char *at) {
    if (!kova_file_open(*fd)) return 4;
    // Room for all of it, the NUL and the read that finds the end, so that a file that holds still never grows the
    // buffer; its size is a hint, as it may change meanwhile. Sizes double, as a growing buffer's do.
    size_t len = 0, cap = KOVA_READ_ALL_INITIAL_CAP;
    LARGE_INTEGER size;
    if (read_kind != KOVA_READ_SMALL_REGULAR && GetFileType(kova_handle(*fd)) == FILE_TYPE_DISK && GetFileSizeEx(kova_handle(*fd), &size) &&
        (uint64_t)size.QuadPart < limit)
        while (cap - 2 < (uint64_t)size.QuadPart && cap <= SIZE_MAX / 2) cap *= 2;
    uint8_t *buf = kova_alloc(cap, at);
    for (;;) {
        if (cap - len < 2) {
            buf = kova_resize(buf, cap * 2, 1, at);
            cap *= 2;
        }
        // One byte past the limit tells that there are more.
        const size_t room = cap - len - 1, left = limit - len;
        const int64_t n = kova_real_file_read(stop, *fd, false, buf + len, room <= left ? room : left + 1, at);
        if (n <= 0 || (uint64_t)n > left) {
            if (n == 0) break;
            free(buf);
            return n < 0 ? (uint8_t)-n : KOVA_READ_TOO_LARGE;
        }
        len += (size_t)n;
    }
    buf[len] = 0;
    kova_drop_string(out);
    *out = (kova_string){buf, len, cap};
    return 0;
}

// A file opened to append to has only the right to that: Windows writes at its end, wherever it is asked to.
KOVA_RT uint8_t kova_native_os_file_write_ref(void *stop, int32_t *fd, const struct kova_native_bytes *bytes, const char *at) {
    if (bytes->count == 0) return 0;
    if (!kova_file_open(*fd)) return 4;
    uint64_t *const place = kova_place(*fd);
    size_t done;
    const uint8_t failure = kova_write_at(*fd, *place, bytes->items, bytes->count, &done, stop, at);
    *place += done;
    return failure;
}

KOVA_RT uint8_t kova_native_os_tty_write_ref(void *stop, int32_t fd, const struct kova_native_bytes *bytes, const char *at) {
    (void)stop, (void)fd, (void)bytes, (void)at;
    return 4;
}
