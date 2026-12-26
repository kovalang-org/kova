// ---- what a child is heard through ----
// A pipe of Windows' can't be waited for, only a read of it: each has one read under way, into bytes of its own.

struct kovac_host_pipe {
    HANDLE from;
    OVERLAPPED read; // its event tells the read's end
    bool reads, ended;
    int32_t err;
    DWORD at, len; // of `bytes`, what nobody has taken yet
    struct kovac_host_pipe *next;
    uint8_t bytes[KOVA_PIPE_ROOM];
};

static struct kovac_host_pipe *kovac_host_pipes;
static SRWLOCK kovac_host_pipes_lock = SRWLOCK_INIT;

// The pipe whose read end `fd` is, or NULL; `take` makes it nobody's.
static struct kovac_host_pipe *kovac_host_pipe_of(int32_t fd, bool take) {
    AcquireSRWLockExclusive(&kovac_host_pipes_lock);
    struct kovac_host_pipe **p = &kovac_host_pipes;
    while (*p != NULL && (*p)->from != kova_handle(fd)) p = &(*p)->next;
    struct kovac_host_pipe *const found = *p;
    if (found != NULL && take) *p = found->next;
    ReleaseSRWLockExclusive(&kovac_host_pipes_lock);
    return found;
}

void kovac_host_stop_guard(int32_t fd) {
    (void)fd; // A job takes the place of the guard.
}

int32_t kovac_host_pipe(int32_t *fds, size_t fds_len) {
    (void)fds_len;
    HANDLE in, out;
    const uint8_t failure = kova_pipe_new(&in, &out, true);
    if (failure != 0) return kovac_host_errno_code_of(failure);
    const HANDLE event = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (event == NULL) {
        const int32_t err = kovac_host_errno_last();
        CloseHandle(in);
        CloseHandle(out);
        return err;
    }
    struct kovac_host_pipe *const p = kova_alloc(sizeof *p, "kova");
    *p = (struct kovac_host_pipe){.from = in, .read = {.hEvent = event}};
    AcquireSRWLockExclusive(&kovac_host_pipes_lock);
    p->next = kovac_host_pipes;
    kovac_host_pipes = p;
    ReleaseSRWLockExclusive(&kovac_host_pipes_lock);
    fds[0] = kovac_host_fd(in, 0);
    fds[1] = kovac_host_fd(out, 0);
    return 0;
}

static void kovac_host_pipe_failed(struct kovac_host_pipe *p, DWORD e) {
    p->reads = false;
    if (e == ERROR_BROKEN_PIPE) p->ended = true;
    else p->err = kovac_host_errno_of(e);
}

// Whether a read of it has something to give now: bytes, the end or a failure. If not, one is under way.
static bool kovac_host_pipe_ready(struct kovac_host_pipe *p) {
    while (p->at == p->len && !p->ended && p->err == 0) {
        if (!p->reads) {
            p->reads = true;
            if (!ReadFile(p->from, p->bytes, sizeof p->bytes, NULL, &p->read) && GetLastError() != ERROR_IO_PENDING) {
                kovac_host_pipe_failed(p, GetLastError());
                break;
            }
        }
        DWORD n;
        if (GetOverlappedResult(p->from, &p->read, &n, FALSE)) {
            // None: a write of nothing.
            p->reads = false;
            p->at = 0;
            p->len = n;
        } else if (GetLastError() == ERROR_IO_INCOMPLETE) {
            return false;
        } else {
            kovac_host_pipe_failed(p, GetLastError());
        }
    }
    return true;
}

int64_t kovac_host_read(int32_t fd, uint8_t *out, size_t out_len) {
    struct kovac_host_pipe *const p = kovac_host_pipe_of(fd, false);
    if (p == NULL) return -EBADF;
    while (!kovac_host_pipe_ready(p)) (void)WaitForSingleObject(p->read.hEvent, INFINITE);
    if (p->err != 0) return -p->err;
    const DWORD left = p->len - p->at, n = left < out_len ? left : (DWORD)out_len;
    memcpy(out, p->bytes + p->at, n);
    p->at += n;
    return n;
}

// A request to end this process ends the wait, as a signal does elsewhere: a child that lives on may keep a pipe open.
int64_t kovac_host_ready(const int32_t *fds, size_t fds_len, int32_t exit_watch, int32_t timeout_ms) {
    HANDLE events[8];
    if (fds_len > sizeof events / sizeof *events - 2) return -EINVAL;
    for (bool waited = false;; waited = true) {
        if (kovac_host_interrupted()) return -EINTR;
        int64_t ready = 0;
        DWORD count = 0;
        for (size_t i = 0; i < fds_len; i++) {
            struct kovac_host_pipe *const p = kovac_host_pipe_of(fds[i], false);
            if (p == NULL) return -EBADF;
            if (kovac_host_pipe_ready(p)) ready |= (int64_t)1 << i;
            events[count++] = p->read.hEvent;
        }
        if (exit_watch >= 0) {
            events[count++] = kova_handle(exit_watch);
            if (WaitForSingleObject(events[count - 1], 0) == WAIT_OBJECT_0) ready |= (int64_t)1 << 31;
        }
        if (ready != 0 || waited) return ready;
        const HANDLE asked = atomic_load(&kovac_host_asked_event);
        if (asked != NULL) events[count++] = asked;
        const DWORD most = timeout_ms < 0 ? INFINITE : (DWORD)timeout_ms;
        if (count == 0) Sleep(most);
        else if (WaitForMultipleObjects(count, events, FALSE, most) == WAIT_FAILED) return -kovac_host_errno_last();
    }
}

// Any handle of this module's; a pipe's read end with the read under way.
void kovac_host_close(int32_t fd) {
    if (fd <= 2) return;
    struct kovac_host_pipe *const p = kovac_host_pipe_of(fd, true);
    if (p != NULL) {
        DWORD n;
        if (p->reads && (CancelIoEx(p->from, &p->read) || GetLastError() == ERROR_NOT_FOUND)) (void)GetOverlappedResult(p->from, &p->read, &n, TRUE);
        CloseHandle(p->read.hEvent);
        free(p);
    }
    (void)CloseHandle(kova_handle(fd));
}
