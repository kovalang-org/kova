// The processes of the real OS (`core/process.h`) on Windows. A child is `CreateProcessW`'s, always told the whole path of
// its program: given a name alone, Windows looks in the working directory first. Beside its handle a child needs nobody to
// take its end, as nothing is left of a process once the last handle of it is closed: so there is no reaper.

// ── Starting ────────────────────────────────────────────────────────────────────────────────

KOVA_SYS uint8_t kova_real_process_pipe(int32_t *reader, int32_t *writer) {
    HANDLE in, out;
    const uint8_t failure = kova_pipe_new(&in, &out, false);
    if (failure != 0) return failure;
    *reader = kova_file_new(in);
    *writer = kova_file_new(out);
    *kova_place(*reader) = *kova_place(*writer) = KOVA_PLACE_PIPE;
    return 0;
}

// A file that holds the `n` bytes at `p`, read-only, at its start, with no name.
static uint8_t kova_process_bytes(HANDLE *out, const uint8_t *p, size_t n, const char *at) {
    HANDLE h;
    uint8_t failure = kova_temp_new(&h, (struct kova_opening){.access = FILE_WRITE_DATA | DELETE, .attributes = FILE_ATTRIBUTE_TEMPORARY, .options = FILE_NON_DIRECTORY_FILE}, at);
    if (failure != 0) return failure;
    for (DWORD wrote; n != 0 && failure == 0; p += wrote, n -= wrote)
        if (!WriteFile(h, p, n < KOVA_CALL_MAX ? (DWORD)n : (DWORD)KOVA_CALL_MAX, &wrote, NULL)) failure = kova_os_failure((kova_sys_error)GetLastError());
    if (failure == 0) failure = kova_open_again(out, h, FILE_GENERIC_READ);
    const NTSTATUS s = kova_remove_open(h);
    if (failure == 0 && !NT_SUCCESS(s)) {
        failure = kova_status_failure(s);
        CloseHandle(*out);
    }
    CloseHandle(h);
    return failure;
}

// The child's handle of the open file `fd`, which it inherits: NULL for a standard stream that this program has none for. A
// file of this program's is open for overlapped calls, which a child doesn't expect: it gets the file opened again, at the
// place where this program is in it.
static uint8_t kova_process_give(HANDLE *out, int32_t fd) {
    const HANDLE self = GetCurrentProcess(), h = kova_file_handle(fd);
    *out = NULL;
    if (h == NULL) return 0;
    HANDLE again = NULL;
    if (fd >= 3 && GetFileType(h) == FILE_TYPE_DISK) {
        IO_STATUS_BLOCK io;
        FILE_ACCESS_INFORMATION may;
        const NTSTATUS s = NtQueryInformationFile(h, &io, &may, sizeof may, FileAccessInformation);
        const uint8_t failure = NT_SUCCESS(s) ? kova_open_again(&again, h, may.AccessFlags) : kova_status_failure(s);
        if (failure != 0) return failure;
        (void)SetFilePointerEx(again, (LARGE_INTEGER){.QuadPart = (int64_t)*kova_place(fd)}, NULL, FILE_BEGIN);
    }
    const BOOL made = DuplicateHandle(self, again != NULL ? again : h, self, out, 0, TRUE, DUPLICATE_SAME_ACCESS);
    const DWORD e = GetLastError();
    if (again != NULL) CloseHandle(again);
    if (!made) *out = NULL;
    return made ? 0 : kova_os_failure((kova_sys_error)e);
}

KOVA_SYS void kova_real_process_start(struct kova_launch *job) {
    const char *const at = job->at;
    struct kova_env e;
    job->failure = kova_env_of(&e, job->steps, job->values, job->step_count, at);
    if (job->failure != 0) return;
    struct kova_path *base = NULL;
    wchar_t *dir = NULL, *path = NULL, *line = NULL;
    bool batch = false;
    struct kova_child c = {.own_group = job->own_group};
    HANDLE from[3] = {NULL, NULL, NULL}, ends[2] = {NULL, NULL}, input = NULL, none = NULL;
    uint8_t failure = job->cwd.ptr == NULL ? 0 : kova_process_directory(job->cwd, &base, &dir, at);
    if (failure == 0) failure = kova_process_program(job->program, job->program, job->args, job->arg_count, &e, base, &path, &line, &batch, at);
    const int fds[3] = {job->stdin_kind == 0 ? -1 : job->stdin_fd, job->stdout_fd, job->stderr_fd};
    for (int i = 0; i < 3 && failure == 0; i++) {
        if (i == 0 && job->stdin_kind == 1) {
            failure = kova_process_bytes(&input, job->bytes, job->byte_count, at);
            if (failure == 0 && !SetHandleInformation(input, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) failure = kova_os_failure((kova_sys_error)GetLastError());
            from[0] = input;
        } else if (fds[i] == -1) {
            if (none == NULL) failure = kova_process_null(&none);
            from[i] = none;
        } else if (fds[i] == -2) {
            from[i] = from[1];
        } else if (fds[i] == -3) {
            failure = kova_pipe_new(&c.pipes[i - 1], &ends[i - 1], true);
            if (failure != 0) c.pipes[i - 1] = ends[i - 1] = NULL;
            else if (!SetHandleInformation(ends[i - 1], HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) failure = kova_os_failure((kova_sys_error)GetLastError());
            from[i] = ends[i - 1];
        } else {
            failure = kova_process_give(&from[i], fds[i]);
        }
    }
    if (failure == 0 && (c.own_group || batch)) {
        c.job = CreateJobObjectW(NULL, NULL);
        // A process may leave it if it asks to, as one may leave a group by POSIX's `setsid`: Windows else refuses to start it.
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION rules = {.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_BREAKAWAY_OK};
        if (c.job == NULL || !SetInformationJobObject(c.job, JobObjectExtendedLimitInformation, &rules, sizeof rules)) failure = kova_os_failure((kova_sys_error)GetLastError());
    }
    // What this program has read of the keys and given to nobody is the child's, which reads them next.
    if (failure == 0 && from[0] != NULL && kova_console_is(from[0])) kova_console_give_back(at);
    if (failure == 0) failure = kova_process_create(&c, path, line, &e, dir, from, at);
    for (int i = 0; i < 3; i++)
        if (from[i] != NULL && from[i] != none && !(i == 2 && fds[2] == -2)) CloseHandle(from[i]);
    if (none != NULL) CloseHandle(none);
    free(line);
    free(path);
    free(dir);
    free(base);
    free(e.at);
    job->failure = failure;
    if (failure != 0) {
        for (int i = 0; i < 2; i++)
            if (c.pipes[i] != NULL) CloseHandle(c.pipes[i]);
        if (c.job != NULL) CloseHandle(c.job);
        return;
    }
    struct kova_child *const made = kova_alloc(sizeof *made, at);
    *made = c;
    job->child = made;
}

// ── Waiting ─────────────────────────────────────────────────────────────────────────────────

// How the child, which has ended, did: an exit code, all 32 bits, or the number of a signal, else 0.
static uint8_t kova_child_exit(struct kova_child *c, uint32_t *code, uint8_t *signal_number) {
    DWORD ended;
    if (!GetExitCodeProcess(c->process, &ended)) return kova_os_failure((kova_sys_error)GetLastError());
    *signal_number = c->killed && ended == KOVA_KILLED_CODE ? 9 : kova_exit_signal(ended);
    if (*signal_number == 2 && c->sent != 0) *signal_number = c->sent;
    *code = *signal_number == 0 ? ended : 0;
    c->over = true;
    return 0;
}

// One of the pipes of `run`, and the read of it that Windows has under way.
struct kova_capture {
    HANDLE pipe; // NULL: at its end
    bool reads;
    OVERLAPPED call;
    struct kova_bytes got;
};

static void kova_capture_start(struct kova_capture *c, size_t most) {
    if (c->pipe == NULL || c->reads) return;
    kova_bytes_reserve(&c->got, KOVA_PIPE_ROOM);
    const size_t room = kova_bytes_tail_room(&c->got);
    const DWORD count = (DWORD)(room < most ? room : most);
    c->reads = ReadFile(c->pipe, (uint8_t *)c->got.f_items + c->got.f_count, count, NULL, &c->call) || GetLastError() == ERROR_IO_PENDING;
    if (!c->reads) c->pipe = NULL; // it has ended, or failed
}

// Takes what the read under way has brought; `wait` for its end.
static void kova_capture_take(struct kova_capture *c, bool wait) {
    if (!c->reads) return;
    DWORD n = 0;
    const bool done = GetOverlappedResult(c->pipe, &c->call, &n, wait);
    const DWORD e = done ? 0 : GetLastError();
    if (e == ERROR_IO_INCOMPLETE) return;
    c->reads = false;
    if (done) c->got.f_count += n;
    else if (e != ERROR_OPERATION_ABORTED) c->pipe = NULL;
}

// Reads both pipes while it waits for the child. After its end it takes what they hold then, not waiting for a process the
// child started that still has them. A stop returns only its reason; `run` drops the child.
KOVA_SYS uint8_t kova_real_process_output(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) {
    struct kova_child *const c = child;
    struct kova_capture all[2] = {{.pipe = c->pipes[0]}, {.pipe = c->pipes[1]}};
    for (int i = 0; i < 2; i++) all[i].call.hEvent = kova_claim_event(false);
    bool done = false;
    int stopped = 0;
    while (!done && stopped == 0) {
        struct kova_sys_ready on[3] = {{c->process}};
        size_t n = 1;
        for (int i = 0; i < 2; i++) {
            kova_capture_start(&all[i], KOVA_CALL_MAX);
            if (all[i].reads) on[n++].handle = all[i].call.hEvent;
        }
        stopped = kova_wait_on(on, n, stop, at);
        for (int i = 0; i < 2; i++) kova_capture_take(&all[i], false);
        done = kova_child_ended(c);
    }
    for (int i = 0; i < 2; i++) {
        if (all[i].reads) (void)CancelIoEx(all[i].pipe, &all[i].call);
        kova_capture_take(&all[i], true);
        DWORD left = 0;
        if (done && all[i].pipe != NULL && !PeekNamedPipe(all[i].pipe, NULL, 0, NULL, &left, NULL)) left = 0;
        for (size_t before; left != 0 && all[i].pipe != NULL; left -= (DWORD)(all[i].got.f_count - before)) {
            before = all[i].got.f_count;
            kova_capture_start(&all[i], left);
            kova_capture_take(&all[i], true);
        }
        CloseHandle(all[i].call.hEvent);
        if (c->pipes[i] != NULL) CloseHandle(c->pipes[i]);
        c->pipes[i] = NULL;
    }
    const uint8_t failure = done ? kova_child_exit(c, code, signal_number) : (uint8_t)stopped;
    if (failure != 0) {
        for (int i = 0; i < 2; i++) kova_bytes_free(all[i].got);
        return failure;
    }
    kova_drop_string(out);
    *out = kova_bytes_string(all[0].got);
    kova_drop_string(err);
    *err = kova_bytes_string(all[1].got);
    return 0;
}

KOVA_SYS uint8_t kova_real_child_wait(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, const char *at) {
    struct kova_child *const c = child;
    if (c->process == NULL) return 4;
    if (kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    while (!kova_child_ended(c)) {
        const struct kova_sys_ready end = {c->process};
        const int stopped = kova_wait_on(&end, 1, stop, at);
        if (stopped != 0 && !kova_child_ended(c)) return (uint8_t)stopped;
    }
    return kova_child_exit(c, code, signal_number);
}

// ── Signals to a child ──────────────────────────────────────────────────────────────────────

// Ends the child, or all in its job: with `own_group` also what is left of the group after its leader's end, until a wait has
// given that. Windows refuses for one that is ending already, which is nothing to say.
static void kova_child_kill(struct kova_child *c) {
    const bool ended = c->over || kova_child_ended(c);
    if (c->over || (ended && !c->own_group)) return;
    if (!ended) c->killed = true;
    if (c->job != NULL) (void)TerminateJobObject(c->job, KOVA_KILLED_CODE);
    else (void)TerminateProcess(c->process, KOVA_KILLED_CODE);
}

// Whether the child is in this program's console, which alone can take an event to it.
static bool kova_child_in_console(const struct kova_child *c, const char *at) {
    DWORD room = 64;
    for (;;) {
        DWORD *const pids = kova_alloc(room * sizeof *pids, at);
        const DWORD n = GetConsoleProcessList(pids, room);
        bool found = false;
        for (DWORD i = 0; i < n && n <= room; i++) found = found || pids[i] == c->pid;
        free(pids);
        if (n <= room) return found;
        room = n;
    }
}

// Windows has no signals. A process can be ended, and a console sends its programs events, a chosen one only to a
// group of processes: Ctrl-Break, as a new group's have Ctrl-C off. For a process that leads no group Windows
// says yes and sends the event to this program's own; so whoever isn't known to lead one in this console gets none. Everything
// else is another failure, 4: nothing here can ask a process to end that wasn't started to be asked.
KOVA_SYS uint8_t kova_real_child_signal(void *child, uint8_t number) {
    struct kova_child *const c = child;
    if (c->process == NULL || c->over) return 0;
    if (number == 9) {
        kova_child_kill(c);
        return 0;
    }
    if (kova_child_ended(c)) return 0;
    if ((number != 2 && number != 15) || !c->own_group || !kova_child_in_console(c, "process::Child.signal")) return kova_child_ended(c) ? 0 : 4;
    c->sent = number;
    return GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, c->pid) ? 0 : kova_os_failure((kova_sys_error)GetLastError());
}

KOVA_SYS uint32_t kova_real_child_pid(const void *child) {
    return ((const struct kova_child *)child)->pid;
}

static void kova_child_let_go(struct kova_child *c) {
    if (c->process != NULL) CloseHandle(c->process);
    if (c->job != NULL) CloseHandle(c->job); // which ends nothing
    c->process = c->job = NULL;
}

KOVA_SYS void kova_real_child_detach(void *child, const char *at) {
    (void)at;
    kova_child_let_go(child);
}

KOVA_SYS void kova_real_child_drop(void *child, const char *at) {
    (void)at;
    struct kova_child *const c = child;
    if (c->process != NULL) kova_child_kill(c);
    kova_child_let_go(c);
    for (int i = 0; i < 2; i++)
        if (c->pipes[i] != NULL) CloseHandle(c->pipes[i]);
    free(c);
}

// ── This program ────────────────────────────────────────────────────────────────────────────

KOVA_SYS uint32_t kova_real_process_pid(void) {
    return GetCurrentProcessId();
}

KOVA_SYS uint8_t kova_real_process_executable(kova_string *out, const char *at) {
    wchar_t *name;
    DWORD n;
    for (DWORD room = MAX_PATH;; room *= 2) {
        name = kova_alloc(room * sizeof *name, at);
        n = GetModuleFileNameW(NULL, name, room);
        if (n != 0 && n < room) break;
        const DWORD e = GetLastError();
        free(name);
        if (n == 0) return kova_os_failure((kova_sys_error)e);
    }
    kova_string text = KOVA_STRING("", 0);
    kova_path_text(&text, name, n, at);
    free(name);
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(text, &failure, at);
    kova_drop_string(&text);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){0});
    failure = NT_SUCCESS(s) ? 0 : kova_path_failure(s, p);
    free(p);
    if (failure != 0) return failure;
    struct kova_path *const whole = kova_final_path(h, &failure, at);
    CloseHandle(h);
    if (whole != NULL) kova_path_text(out, whole->at, whole->units, at);
    free(whole);
    return failure;
}

// A path is given back as it was written, with the end that was added.
KOVA_SYS uint8_t kova_real_process_find(kova_string name, const kova_string *steps, const kova_string *values, size_t step_count, kova_string *out, const char *at) {
    struct kova_path *p;
    if (kova_program_is_path(name)) {
        size_t added;
        uint8_t ignored;
        p = kova_program_at(name, NULL, &added, &ignored, at);
        if (p == NULL) return KOVA_UNKNOWN_PROGRAM;
        struct kova_bytes text = {0};
        kova_put(&text, name.ptr, name.len);
        if (added < KOVA_PROGRAM_ENDS) kova_puts(&text, kova_program_ends[added]);
        kova_drop_string(out);
        *out = kova_bytes_string(text);
    } else {
        struct kova_env e;
        const uint8_t failure = kova_env_of(&e, steps, values, step_count, at);
        if (failure != 0) return failure;
        p = kova_program_find(name, &e, at);
        free(e.at);
        if (p == NULL) return KOVA_UNKNOWN_PROGRAM;
        kova_path_text(out, p->at, p->units, at);
    }
    free(p);
    return 0;
}
