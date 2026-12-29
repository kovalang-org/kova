// Reading and writing open files, pipes and the standard streams on Windows (`os/sys.h`, "Subjects an OS may lack").
//
// A file of the program's own is open for overlapped calls: each says where in the file it reads or writes, so
// tasks that share a file for reads at offsets don't meet, and a stop can end it. It returns only once Windows is done with
// the caller's bytes: a stop asks Windows to give the call up, and then waits for its end. If the call was done first, that
// is the result.
//
// A pipe of the program's own isn't: each end may go to a child, any program, which makes plain calls. On a handle open for
// overlapped ones these can return before they are done, once two threads or two programs write to it at a time.
//
// A standard stream may be open either way, and to ask which would wait for a read under way. So where a stop may have to
// end a call on one, another thread makes it: it is right for both, and the stop's `CancelIoEx` ends it on both.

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
static int64_t kova_read_at(HANDLE h, uint64_t offset, uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    struct kova_overlapped o;
    uint8_t failure = kova_overlapped_start(&o, offset);
    if (failure != 0) return -(int64_t)failure;
    failure = kova_overlapped_end(h, &o, ReadFile(h, items, (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX), NULL, &o.call), stop, at);
    if (failure == 0) return o.done;
    return o.e == ERROR_HANDLE_EOF || o.e == ERROR_BROKEN_PIPE ? 0 : -(int64_t)failure;
}

// All `count` bytes: how many were written before a failure into `*done`.
static uint8_t kova_write_at(HANDLE h, uint64_t offset, const uint8_t *items, size_t count, size_t *done, const struct kova_stop *stop, const char *at) {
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

// ── The standard streams ────────────────────────────────────────────────────────────────────

// Reads, and writes that a stop may end: one at a time on each stream, as no stop could end a second one that Windows holds
// back behind the first. One held back behind another stream's or another program's, with the same handle, ends only after that.
static struct kova_claim kova_std_claims[3];

struct kova_std_call {
    struct kova_claim *turn; // or NULL, where the handle is one owner's
    HANDLE h, over; // over: an event
    uint8_t *in; // or NULL, and
    const uint8_t *out;
    DWORD count;
    uint8_t failure;
    struct kova_overlapped o;
};

static void kova_std_call_run(void *p) {
    struct kova_std_call *const c = p;
    const BOOL made = c->in != NULL ? ReadFile(c->h, c->in, c->count, NULL, &c->o.call) : WriteFile(c->h, c->out, c->count, NULL, &c->o.call);
    c->failure = kova_overlapped_end(c->h, &c->o, made, NULL, NULL);
    SetEvent(c->over); // the last of `*c`
}

// Makes the call, which `c` holds but for its events: 0 with the bytes, the reason of `stop`, or the failure.
static uint8_t kova_std_call(struct kova_std_call *c, const struct kova_stop *stop, const char *at) {
    int stopped = c->turn == NULL ? 0 : kova_claim_take(c->turn, false, stop, at);
    if (stopped != 0) return (uint8_t)stopped;
    uint8_t failure = kova_overlapped_start(&c->o, 0);
    if (failure == 0 && stop == NULL) {
        c->over = NULL;
        kova_std_call_run(c);
        failure = c->failure;
    } else if (failure == 0) {
        c->over = kova_claim_event(false);
        const struct kova_sys_ready over = {c->over};
        kova_thread_go(kova_std_call_run, c, at);
        while (stopped == 0 && WaitForSingleObject(c->over, 0) != WAIT_OBJECT_0) stopped = kova_wait_on(&over, 1, stop, at);
        // Again until it has ended, as there is nothing to end before the other thread has begun.
        while (WaitForSingleObject(c->over, 0) != WAIT_OBJECT_0) {
            (void)CancelIoEx(c->h, &c->o.call);
            (void)WaitForSingleObject(c->over, 1);
        }
        CloseHandle(c->over);
        failure = c->failure != 0 && c->o.e == ERROR_OPERATION_ABORTED && stopped != 0 ? (uint8_t)stopped : c->failure;
    }
    if (c->turn != NULL) kova_claim_give(c->turn);
    return failure;
}

// A file has the place that every program with this handle reads on from. Windows keeps none for one open for overlapped
// calls, where it is this program's.
static int64_t kova_std_read(int32_t fd, HANDLE h, uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    const DWORD piece = (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX);
    if (GetFileType(h) == FILE_TYPE_DISK) {
        DWORD n = 0;
        const uint8_t stopped = kova_claim_take(&kova_std_claims[fd], false, stop, at);
        if (stopped != 0) return -(int64_t)stopped;
        const kova_sys_error e = ReadFile(h, items, piece, &n, NULL) ? 0 : (kova_sys_error)GetLastError();
        int64_t got = e == 0 ? n : e == ERROR_HANDLE_EOF ? 0 : -(int64_t)kova_os_failure(e);
        if (e == ERROR_INVALID_PARAMETER) {
            uint64_t *const place = kova_place((int32_t)(intptr_t)h);
            got = kova_read_at(h, *place, items, piece, stop, at);
            if (got > 0) *place += (uint64_t)got;
        }
        kova_claim_give(&kova_std_claims[fd]);
        return got;
    }
    for (;;) {
        struct kova_std_call c = {.turn = &kova_std_claims[fd], .h = h, .in = items, .count = piece};
        const uint8_t failure = kova_std_call(&c, stop, at);
        if (failure == 0 || c.o.e == ERROR_MORE_DATA) return c.o.done;
        if (c.o.e == ERROR_HANDLE_EOF || c.o.e == ERROR_BROKEN_PIPE) return 0;
        // An empty pipe that whoever made it set not to wait: no event says when there is more.
        if (c.o.e != ERROR_NO_DATA) return -(int64_t)failure;
        const uint8_t stopped = kova_stop_sleep(stop, 1000000, at);
        if (stopped != 0) return -(int64_t)stopped;
    }
}

// All the bytes, as a print, but that a stop ends it also while a pipe is full.
static uint8_t kova_std_write(int32_t fd, const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    const HANDLE h = kova_file_handle(fd);
    if (fd == 0 || h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    if (stop == NULL || GetFileType(h) == FILE_TYPE_DISK || kova_console_is(h)) return kova_os_print_write((void *)stop, fd == 2, items, count, at);
    while (count != 0) {
        struct kova_std_call c = {.turn = &kova_std_claims[fd], .h = h, .out = items, .count = (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX)};
        const uint8_t failure = kova_std_call(&c, stop, at);
        if (failure != 0) return c.o.e == 0 || c.o.e == ERROR_OPERATION_ABORTED ? failure : kova_print_failure(fd == 2, c.o.e);
        items += c.o.done;
        count -= c.o.done;
        const uint8_t stopped = c.o.done == 0 ? kova_stop_sleep(stop, 1000000, at) : 0;
        if (stopped != 0) return stopped;
    }
    return 0;
}

// Keeps the place of a standard stream's file over calls at an offset, which move it: `*place` has it until the end.
static void kova_std_place_begin(int32_t fd, HANDLE h, LARGE_INTEGER *place, const char *at) {
    if (fd >= 3) return;
    (void)kova_claim_take(&kova_std_claims[fd], false, NULL, at);
    if (!SetFilePointerEx(h, (LARGE_INTEGER){.QuadPart = 0}, place, FILE_CURRENT)) place->QuadPart = 0;
}

static void kova_std_place_end(int32_t fd, HANDLE h, LARGE_INTEGER place) {
    if (fd >= 3) return;
    (void)SetFilePointerEx(h, place, NULL, FILE_BEGIN);
    kova_claim_give(&kova_std_claims[fd]);
}

// ── The program's own pipes ─────────────────────────────────────────────────────────────────

// The place of a pipe's end, which has none (`kova_place`).
#define KOVA_PLACE_PIPE UINT64_MAX

// A call that Windows can end at once is made here, and only one that may wait, which a stop has to end, by another thread.
// An end has one owner, so nobody else empties or fills the pipe from this side between the look and the call.
static uint8_t kova_pipe_call(struct kova_std_call *c, const struct kova_stop *stop, const char *at) {
    if (stop == NULL) return kova_std_call(c, NULL, at);
    DWORD there = 0;
    FILE_PIPE_LOCAL_INFORMATION room;
    IO_STATUS_BLOCK io;
    bool waits;
    if (c->in != NULL) {
        waits = PeekNamedPipe(c->h, NULL, 0, NULL, &there, NULL) && there == 0;
    } else {
        waits = NT_SUCCESS(NtQueryInformationFile(c->h, &io, &room, sizeof room, FilePipeLocalInformation)) && room.WriteQuotaAvailable < c->count;
        if (waits && room.WriteQuotaAvailable != 0) c->count = room.WriteQuotaAvailable, waits = false;
    }
    return kova_std_call(c, waits ? stop : NULL, at);
}

static int64_t kova_pipe_read(HANDLE h, uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    struct kova_std_call c = {.h = h, .in = items, .count = (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX)};
    const uint8_t failure = kova_pipe_call(&c, stop, at);
    return failure == 0 ? c.o.done : c.o.e == ERROR_BROKEN_PIPE ? 0 : -(int64_t)failure;
}

static uint8_t kova_pipe_write(HANDLE h, const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    while (count != 0) {
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        struct kova_std_call c = {.h = h, .out = items, .count = (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX)};
        const uint8_t failure = kova_pipe_call(&c, stop, at);
        if (failure != 0) return failure;
        items += c.o.done;
        count -= c.o.done;
    }
    return 0;
}

// ── What `core/streams.h` asks ──────────────────────────────────────────────────────────────

KOVA_SYS int64_t kova_real_file_read(const struct kova_stop *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) {
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return -(int64_t)kova_os_failure(ERROR_INVALID_HANDLE);
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return -(int64_t)stopped;
    if (count == 0) return 0; // Windows would wait for a pipe to have some
    if (!regular && kova_console_is(h)) return kova_console_read(h, items, count, stop, at);
    if (fd < 3) return kova_std_read(fd, h, items, count, stop, at);
    uint64_t *const place = kova_place(fd);
    if (*place == KOVA_PLACE_PIPE) return kova_pipe_read(h, items, count, stop, at);
    const int64_t n = kova_read_at(h, *place, items, count, stop, at);
    if (n > 0) *place += (uint64_t)n;
    return n;
}

KOVA_SYS uint8_t kova_real_read_exact_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, uint8_t *items, size_t count, const char *at) {
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    if (GetFileType(h) != FILE_TYPE_DISK) return 4;
    LARGE_INTEGER place;
    uint8_t failure = 0;
    kova_std_place_begin(fd, h, &place, at);
    for (size_t done = 0; done < count && failure == 0;) {
        failure = (uint8_t)kova_stop_reason(stop);
        if (failure == 0 && done > INT64_MAX - offset) failure = 4;
        if (failure != 0) break;
        const int64_t n = kova_read_at(h, offset + done, items + done, count - done, stop, at);
        if (n > 0) done += (size_t)n;
        else failure = n < 0 ? (uint8_t)-n : KOVA_UNEXPECTED_EOF;
    }
    kova_std_place_end(fd, h, place);
    return failure;
}

KOVA_SYS uint8_t kova_real_write_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, const uint8_t *items, size_t count) {
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    if (GetFileType(h) != FILE_TYPE_DISK) return 4;
    LARGE_INTEGER place;
    size_t done;
    kova_std_place_begin(fd, h, &place, NULL);
    const uint8_t failure = kova_write_at(h, offset, items, count, &done, stop, NULL);
    kova_std_place_end(fd, h, place);
    return failure;
}

// Windows refuses to cut a file short of what a mapping shows of it: 6.
KOVA_SYS uint8_t kova_real_set_size(const struct kova_stop *stop, int32_t fd, uint64_t size) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    const NTSTATUS s = kova_set_size(h, size);
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

KOVA_SYS uint8_t kova_real_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    struct kova_facts f;
    const uint8_t failure = kova_facts(h, &f);
    if (failure != 0) return failure;
    *kind = f.kind;
    *size = (uint64_t)f.all.EndOfFile.QuadPart;
    *mode = f.mode;
    *seconds = kova_time_from(f.all.LastWriteTime, nanos);
    return 0;
}

KOVA_SYS bool kova_real_is_tty(int32_t fd) {
    const HANDLE h = kova_file_handle(fd);
    return h != NULL && kova_console_is(h);
}

// The view keeps the file, not its name or a handle of it.
KOVA_SYS uint8_t kova_real_file_map(const struct kova_stop *stop, int32_t fd, struct kova_file_mapping *out) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    const HANDLE h = kova_file_handle(fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    if (GetFileType(h) != FILE_TYPE_DISK) return 4;
    LARGE_INTEGER end;
    if (!GetFileSizeEx(h, &end)) return kova_os_failure((kova_sys_error)GetLastError());
    const uint64_t size = (uint64_t)end.QuadPart;
    if (size > (uint64_t)PTRDIFF_MAX - 65535) return KOVA_READ_TOO_LARGE;
    if (size == 0) return 0;
    const HANDLE map = CreateFileMappingW(h, NULL, PAGE_READONLY, (DWORD)(size >> 32), (DWORD)size, NULL);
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
    // A handle with this number may come to be a standard stream's, which begins at its start.
    if (file >= 3) *kova_place(file) = 0;
    CloseHandle(kova_handle(file));
}

KOVA_RT uint8_t kova_os_read_all(void *stop, int32_t *fd, uint8_t read_kind, size_t limit, kova_string *out, const char *at) {
    const HANDLE h = kova_file_handle(*fd);
    if (h == NULL) return kova_os_failure(ERROR_INVALID_HANDLE);
    // Room for all of it, the NUL and the read that finds the end, so that a file that holds still never grows the
    // buffer; its size is a hint, as it may change meanwhile. Sizes double, as a growing buffer's do.
    size_t len = 0, cap = KOVA_READ_ALL_INITIAL_CAP;
    LARGE_INTEGER size;
    if (read_kind != KOVA_READ_SMALL_REGULAR && GetFileType(h) == FILE_TYPE_DISK && GetFileSizeEx(h, &size) &&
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
    if (*fd < 3) return kova_std_write(*fd, bytes->items, bytes->count, stop, at);
    uint64_t *const place = kova_place(*fd);
    if (*place == KOVA_PLACE_PIPE) return kova_pipe_write(kova_handle(*fd), bytes->items, bytes->count, stop, at);
    size_t done;
    const uint8_t failure = kova_write_at(kova_handle(*fd), *place, bytes->items, bytes->count, &done, stop, at);
    *place += done;
    return failure;
}

// Whether `fd`, which may be a standard stream too, is the console: a console is no other than the program's.
static bool kova_tty_is(int32_t fd) {
    return fd >= 3 || kova_real_is_tty(fd);
}

KOVA_RT uint8_t kova_native_os_tty_write_ref(void *stop, int32_t fd, const struct kova_native_bytes *bytes, const char *at) {
    if (!kova_tty_is(fd)) return 4;
    if (bytes->count == 0) return 0;
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    const HANDLE out = kova_console_open(L"CONOUT$");
    if (out == INVALID_HANDLE_VALUE) return kova_os_failure((kova_sys_error)GetLastError());
    const kova_sys_error e = kova_print_console(out, &kova_print_streams[2], bytes->items, bytes->count, at);
    CloseHandle(out);
    return e == 0 ? 0 : kova_os_failure(e);
}

KOVA_SYS int64_t kova_sys_log(const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    HANDLE h = kova_file_handle(2);
    if (h == NULL) return -1;
    if (GetFileType(h) != FILE_TYPE_PIPE)
        return kova_os_print_write(NULL, true, items, count, at) == 0 ? (int64_t)count : -1;
    // A cancelled oversized WriteFile needn't say how much the reader saw. Write
    // only the available prefix, then let the shared wait retry a pipe with no room.
    // Another process may take the room first: the call must still be stoppable.
    struct kova_claim *turn = &kova_std_claims[2];
    if (kova_claim_take(turn, false, stop, at)) return -1;
    FILE_PIPE_LOCAL_INFORMATION room;
    IO_STATUS_BLOCK io;
    const bool known = NT_SUCCESS(NtQueryInformationFile(h, &io, &room, sizeof room, FilePipeLocalInformation));
    if (known && count > room.WriteQuotaAvailable) count = room.WriteQuotaAvailable;
    // Only an already stopped caller (including recovery after loss) gets a probe.
    // An active caller has the remainder of its normal deadline, even on a slow pipe.
    struct kova_stop probe = {.until = kova_sys_monotonic() + 1000000, .due = KOVA_TIMED_OUT};
    if (kova_stop_reason(stop)) stop = &probe;
    struct kova_std_call c = {.h = h, .out = items, .count = (DWORD)(count < KOVA_CALL_MAX ? count : KOVA_CALL_MAX)};
    int64_t n = 0;
    if (stop == &probe && !known) n = -1;
    else if (count != 0) n = kova_std_call(&c, stop, at) == 0 ? (int64_t)c.o.done : -1;
    kova_claim_give(turn);
    return n;
}
