// ---- files ----

// The directory to go back to, while a batch row runs in another: Windows gives a process a path for it, not a handle.
static wchar_t *_Atomic kovac_host_batch_back;

int32_t kovac_host_batch_enter(const uint8_t *path, size_t path_len) {
    int32_t err;
    struct kova_path *const p = kovac_host_path(path, path_len, &err);
    if (p == NULL) return -err;
    wchar_t *const back = kova_wide_cwd("kova"), *none = NULL;
    if (!atomic_compare_exchange_strong(&kovac_host_batch_back, &none, back)) {
        free(back);
        free(p);
        return -EBUSY;
    }
    // Win32's spelling: `C:\a`, or `\\server\share`.
    const bool share = _wcsnicmp(p->at + 4, L"UNC\\", 4) == 0;
    if (share) p->at[6] = '\\';
    err = SetCurrentDirectoryW(p->at + (share ? 6 : 4)) ? 0 : kovac_host_errno_last();
    free(p);
    if (err == 0) return 0;
    atomic_store(&kovac_host_batch_back, NULL);
    free(back);
    return -err;
}

int32_t kovac_host_batch_restore(int32_t saved) {
    (void)saved;
    wchar_t *const back = atomic_load(&kovac_host_batch_back);
    const int32_t err = SetCurrentDirectoryW(back) ? 0 : kovac_host_errno_last();
    if (err == 0) atomic_store(&kovac_host_batch_back, NULL);
    free(back);
    return err;
}

// The most bytes of one call, which counts them in 32 bits.
#define KOVA_HOST_CALL ((DWORD)1 << 30)

int64_t kovac_host_read_at(int32_t fd, uint8_t *out, size_t out_len, uint64_t offset) {
    size_t done = 0;
    while (done < out_len) {
        const uint64_t at = offset + done;
        OVERLAPPED where = {.Offset = (DWORD)at, .OffsetHigh = (DWORD)(at >> 32)};
        const size_t left = out_len - done;
        DWORD n;
        if (!ReadFile(kova_handle(fd), out + done, left < KOVA_HOST_CALL ? (DWORD)left : KOVA_HOST_CALL, &n, &where)) {
            if (GetLastError() == ERROR_HANDLE_EOF) break;
            return -kovac_host_errno_last();
        }
        if (n == 0) break;
        done += n;
    }
    return (int64_t)done;
}

int32_t kovac_host_write_at(int32_t fd, const uint8_t *data, size_t data_len, uint64_t offset) {
    size_t done = 0;
    while (done < data_len) {
        const uint64_t at = offset + done;
        OVERLAPPED where = {.Offset = (DWORD)at, .OffsetHigh = (DWORD)(at >> 32)};
        const size_t left = data_len - done;
        DWORD n;
        if (!WriteFile(kova_handle(fd), data + done, left < KOVA_HOST_CALL ? (DWORD)left : KOVA_HOST_CALL, &n, &where))
            return kovac_host_errno_last();
        done += n;
    }
    return 0;
}

bool kovac_host_executable(const uint8_t *path, size_t path_len) {
    int32_t err;
    struct kova_path *const p = kovac_host_path(path, path_len, &err);
    if (p == NULL) return false;
    HANDLE h;
    struct kova_facts f;
    const bool opened = !p->literal && NT_SUCCESS(kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_EXECUTE}));
    const bool ok = opened && kova_facts(h, &f) == 0 && f.kind == 1;
    if (opened) CloseHandle(h);
    free(p);
    return ok;
}

int32_t kovac_host_open_dir(int32_t parent, const char *name) {
    int32_t err;
    // Its rules too, by which a file made in it may be narrower.
    const HANDLE h = kovac_host_open(parent, name, (struct kova_opening){
        .access = FILE_LIST_DIRECTORY | FILE_TRAVERSE | READ_CONTROL, .options = FILE_DIRECTORY_FILE}, &err);
    return kovac_host_fd(h, err);
}

// Makes a new file or directory in the open directory, under the ceiling of `mode`: its handle, or NULL with an errno.
static HANDLE kovac_host_make(int32_t dir, const char *name, struct kova_opening o, uint32_t mode, int32_t *err) {
    struct kova_rules rules = {0};
    const uint8_t failure = kova_rules_new(&rules, kova_handle(dir), kova_mode_ceiling(mode), (o.options & FILE_DIRECTORY_FILE) != 0, NULL, "kova");
    o.how = FILE_CREATE;
    o.links = KOVA_LINK_ITSELF;
    o.rules = rules.sd;
    *err = kovac_host_errno_code_of(failure);
    const HANDLE h = failure == 0 ? kovac_host_open(dir, name, o, err) : NULL;
    kova_rules_free(&rules);
    return h;
}

int32_t kovac_host_mkdir_at(int32_t dir, const char *name, uint32_t mode) {
    int32_t err;
    const HANDLE h = kovac_host_make(dir, name, (struct kova_opening){.options = FILE_DIRECTORY_FILE}, mode, &err);
    if (h != NULL) CloseHandle(h);
    return err;
}

// Windows locks no directory. The lock is an object of the system's named by the directory, which is there as long as
// someone has it open, however that process ends: who makes it has the lock. It holds on this machine alone. Any user can
// make such an object, so the name has the time the directory was made too: only who may look at the directory can take
// its lock, as on a Unix.
int32_t kovac_host_dir_lock(int32_t dir) {
    struct kova_identity id;
    struct kova_facts f;
    uint8_t failure = kova_identity(kova_handle(dir), &id);
    if (failure == 0) failure = kova_facts(kova_handle(dir), &f);
    if (failure != 0) return -kovac_host_errno_code_of(failure);
    wchar_t name[] = L"Global\\kova-0123456789abcdef-0123456789abcdef-0123456789abcdef-0123456789abcdef";
    const uint64_t words[] = {id.volume, id.high, id.low, (uint64_t)f.all.CreationTime.QuadPart};
    for (int w = 0; w < 4; w++)
        for (int i = 0; i < 16; i++) name[12 + 17 * w + i] = L"0123456789abcdef"[words[w] >> (60 - 4 * i) & 15];
    const HANDLE h = CreateEventW(NULL, TRUE, FALSE, name);
    const DWORD e = GetLastError();
    if (h != NULL && e != ERROR_ALREADY_EXISTS) return kovac_host_fd(h, 0);
    if (h != NULL) CloseHandle(h);
    // Another user's can't be opened, but is there; so is an object of another kind.
    return h != NULL || e == ERROR_ACCESS_DENIED || e == ERROR_INVALID_HANDLE ? -EAGAIN : -kovac_host_errno_of(e);
}

bool kovac_host_same_file(int32_t fd, const char *path) {
    int32_t err;
    struct kova_identity opened, named;
    const HANDLE h = kovac_host_open(-1, path, (struct kova_opening){0}, &err);
    if (h == NULL) return false;
    const bool same = kova_identity(h, &named) == 0 && kova_identity(kova_handle(fd), &opened) == 0 && kova_identity_same(&named, &opened);
    CloseHandle(h);
    return same;
}

bool kovac_host_is_dir_at(int32_t fd, const char *name) {
    int32_t err;
    struct kova_facts f;
    const HANDLE h = kovac_host_open(fd, name, (struct kova_opening){.links = KOVA_LINK_ITSELF}, &err);
    if (h == NULL) return false;
    const bool dir = kova_facts(h, &f) == 0 && f.kind == 2;
    CloseHandle(h);
    return dir;
}

// Whether something has the file so that nobody may write to it or put another in its place: it is a running program's, or
// open without sharing writes or deletion, as a scanner may open a new file.
static bool kovac_host_held(int32_t dir, const char *name) {
    const kova_string text = KOVA_STRING(name, strlen(name));
    struct kova_path *const p = kova_entry_new(text, "kova");
    if (p == NULL) return false;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.in = kova_handle(dir), .access = FILE_WRITE_DATA | DELETE, .links = KOVA_LINK_REFUSED});
    free(p);
    if (NT_SUCCESS(s)) CloseHandle(h);
    return (uint32_t)s == 0xc0000043; // `STATUS_SHARING_VIOLATION`
}

int32_t kovac_host_exchange_at(int32_t dir, const char *name, const char *target) {
    (void)dir;
    (void)name;
    (void)target;
    return -1;
}

// As long as a scanner may have a new file.
#define KOVA_HOST_PATIENCE 1000

int32_t kovac_host_transfer_at(int32_t from, const char *name, int32_t to, const char *target, bool link) {
    int32_t err;
    struct kova_path *const p = kova_entry_new(KOVA_STRING(target, strlen(target)), "kova");
    if (p == NULL) return EINVAL;
    const uint64_t begun = GetTickCount64();
    for (DWORD pause = 10;; pause *= 2) {
        const HANDLE h = kovac_host_open(from, name, (struct kova_opening){
            .access = link ? FILE_WRITE_ATTRIBUTES : DELETE, .links = KOVA_LINK_ITSELF}, &err);
        if (h != NULL) {
            err = kovac_host_errno_status(kova_publish_open(h, kova_handle(to), p->at, p->units, link ? KOVA_LINK_ENTRY : KOVA_MOVE_REPLACE, "kova"));
            CloseHandle(h);
        }
        if (err != EACCES || link || !(kovac_host_held(to, target) || kovac_host_held(from, name))) break;
        err = ETXTBSY;
        const uint64_t elapsed = GetTickCount64() - begun;
        if (elapsed >= KOVA_HOST_PATIENCE) break;
        const DWORD left = KOVA_HOST_PATIENCE - (DWORD)elapsed;
        Sleep(pause < left ? pause : left);
    }
    free(p);
    return err;
}

int32_t kovac_host_unlink_at(int32_t fd, const char *name, bool dir) {
    int32_t err;
    struct kova_facts f;
    const HANDLE h = kovac_host_open(fd, name, (struct kova_opening){.access = DELETE, .links = KOVA_LINK_ITSELF}, &err);
    if (h == NULL) return err;
    err = kovac_host_errno_code_of(kova_facts(h, &f));
    if (err == 0 && dir != (f.kind == 2)) err = dir ? ENOTDIR : EISDIR;
    if (err == 0) err = kovac_host_errno_status(kova_remove_open(h));
    CloseHandle(h);
    return err;
}

// Each entry is opened as itself, a link too, from the directory above, and removed by that handle: nothing is reached
// through a name another process changes meanwhile.
static void kovac_host_clear(HANDLE dir) {
    _Alignas(8) uint8_t found[8192];
    FILE_INFO_BY_HANDLE_CLASS from = FileFullDirectoryRestartInfo;
    while (GetFileInformationByHandleEx(dir, from, found, sizeof found)) {
        from = FileFullDirectoryInfo;
        for (const FILE_FULL_DIR_INFO *e = (void *)found;; e = (const void *)((const uint8_t *)e + e->NextEntryOffset)) {
            const size_t units = e->FileNameLength / sizeof(wchar_t);
            const bool dots = e->FileName[0] == '.' && (units == 1 || (units == 2 && e->FileName[1] == '.'));
            HANDLE h;
            if (!dots && NT_SUCCESS(kova_nt_open(&h, NULL, (struct kova_opening){
                             .in = dir, .at = e->FileName, .units = units, .access = DELETE, .links = KOVA_LINK_ITSELF}))) {
                HANDLE in;
                if (kova_remove_open(h) == KOVA_STATUS_DIRECTORY_NOT_EMPTY && kova_open_again(&in, h, FILE_LIST_DIRECTORY) == 0) {
                    kovac_host_clear(in);
                    CloseHandle(in);
                    (void)kova_remove_open(h);
                }
                CloseHandle(h);
            }
            if (e->NextEntryOffset == 0) break;
        }
    }
}

void kovac_host_clear_dir(int32_t fd) {
    HANDLE dir;
    // Opened again, as a listing keeps its place in the handle.
    if (kova_open_again(&dir, kova_handle(fd), FILE_LIST_DIRECTORY) != 0) return;
    kovac_host_clear(dir);
    CloseHandle(dir);
}

// Read-only as the source is, and with its rules, which may not be its folder's.
int32_t kovac_host_open_rewrite(int32_t dir, const char *source, const char *staged) {
    int32_t err;
    struct kova_facts f;
    const HANDLE old = kovac_host_open(dir, source, (struct kova_opening){.access = READ_CONTROL, .links = KOVA_LINK_ITSELF}, &err);
    if (old == NULL) return -err;
    err = kovac_host_errno_code_of(kova_facts(old, &f));
    if (err == 0 && f.kind == 3) err = ELOOP;
    const bool ruled = kova_keeps_rules(old);
    PSECURITY_DESCRIPTOR rules = NULL;
    if (err == 0 && ruled && (rules = kova_rules_of(old, "kova")) == NULL) err = kovac_host_errno_last();
    CloseHandle(old);
    HANDLE h = NULL;
    if (err == 0)
        h = kovac_host_open(dir, staged, (struct kova_opening){.access = FILE_WRITE_DATA | DELETE | (ruled ? WRITE_DAC : 0u), .how = FILE_CREATE, .links = KOVA_LINK_ITSELF,
            .attributes = f.all.FileAttributes & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)}, &err);
    if (h != NULL && ruled) err = kovac_host_errno_code_of(kova_rules_set(h, rules));
    free(rules);
    if (h == NULL || err == 0) return kovac_host_fd(h, err);
    (void)kova_remove_open(h);
    CloseHandle(h);
    return -err;
}

int32_t kovac_host_sync_file(int32_t fd) {
    return FlushFileBuffers(kova_handle(fd)) ? 0 : kovac_host_errno_last();
}

// Closing reports nothing here.
int32_t kovac_host_settle_file(int32_t fd) {
    (void)fd;
    return 0;
}

// Writable too, as Windows writes a file through to the disk for no other handle.
int32_t kovac_host_open_product(int32_t dir, const char *name, uint32_t *mode) {
    int32_t err;
    struct kova_facts f;
    const HANDLE h = kovac_host_open(dir, name, (struct kova_opening){.access = FILE_READ_DATA | FILE_WRITE_DATA}, &err);
    if (h == NULL) return -err;
    err = kovac_host_errno_code_of(kova_facts(h, &f));
    if (err == 0 && f.kind != 1) err = EINVAL;
    *mode = 0755;
    if (err == 0) return kovac_host_fd(h, 0);
    CloseHandle(h);
    return -err;
}

// Its rules are those its folder gives, whatever the mode: a file moved to another folder keeps the rules it was made with,
// and the stage's are the destination's.
int32_t kovac_host_create_product(int32_t dir, const char *name, uint32_t mode) {
    (void)mode;
    int32_t err;
    const HANDLE h = kovac_host_open(dir, name, (struct kova_opening){.access = FILE_WRITE_DATA, .how = FILE_CREATE, .links = KOVA_LINK_ITSELF}, &err);
    return kovac_host_fd(h, err);
}

int32_t kovac_host_set_file_mode(int32_t fd, uint32_t mode) {
    (void)fd;
    (void)mode;
    return 0;
}

int32_t kovac_host_open_read(const uint8_t *path, size_t path_len) {
    int32_t err;
    struct kova_path *const p = kovac_host_path(path, path_len, &err);
    if (p == NULL) return -err;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_READ_DATA});
    err = NT_SUCCESS(s) ? 0 : kovac_host_errno_path(s, p);
    free(p);
    return kovac_host_fd(NT_SUCCESS(s) ? h : NULL, err);
}

int32_t kovac_host_output_mode(int32_t file, int32_t dir) {
    const HANDLE h = kova_handle(file);
    struct kova_facts facts;
    if (kova_facts(h, &facts) != 0 || facts.kind != 1 ||
        (facts.all.FileAttributes & (FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_REPARSE_POINT))) return -EACCES;
    // Publication creates a stage in the destination and replaces the program. Reopen the
    // pinned objects to check access and sharing without changing either of them.
    HANDLE probe;
    if (kova_open_again(&probe, kova_handle(dir), FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY | FILE_DELETE_CHILD) != 0) return -EACCES;
    CloseHandle(probe);
    if (kova_open_again(&probe, h, FILE_WRITE_DATA | DELETE) != 0) return -EACCES;
    CloseHandle(probe);
    return (int32_t)facts.mode;
}

// Windows has no number for a boot, and needs none: the wall clock less the time since is another after each. That
// time leaves sleep out, so a sleep makes a new one too. The two clocks move together, at the system's tick: read until
// both are of one tick, their difference stays as it is until someone sets the clock.
bool kovac_host_boot(uint8_t *id, size_t len, int64_t *times, size_t count) {
    static const char none[] = "00000000-0000-0000-0000-000000000000";
    if (len != sizeof none || count != 2) return false;
    memcpy(id, none, sizeof none);
    ULONGLONG before, after;
    FILETIME wall;
    do {
        if (!QueryUnbiasedInterruptTime(&before)) return false;
        GetSystemTimeAsFileTime(&wall);
        (void)QueryUnbiasedInterruptTime(&after);
    } while (before != after);
    uint32_t nanos;
    const int64_t seconds = kova_time_from((LARGE_INTEGER){.LowPart = wall.dwLowDateTime, .HighPart = (LONG)wall.dwHighDateTime}, &nanos);
    times[0] = seconds * 1000000000 + nanos;
    times[1] = (int64_t)before * 100;
    return true;
}

// Whether the file is on a disk of this machine whose file system keeps the time of every change.
static bool kovac_host_local(HANDLE h) {
    FILE_FS_DEVICE_INFORMATION device;
    IO_STATUS_BLOCK io;
    wchar_t name[16];
    return NT_SUCCESS(NtQueryVolumeInformationFile(h, &io, &device, sizeof device, FileFsDeviceInformation)) &&
           (device.Characteristics & FILE_REMOTE_DEVICE) == 0 &&
           GetVolumeInformationByHandleW(h, NULL, 0, NULL, NULL, NULL, name, sizeof name / sizeof *name) &&
           (wcscmp(name, L"NTFS") == 0 || wcscmp(name, L"ReFS") == 0);
}

bool kovac_host_root_owned(const char *path) {
    (void)path;
    return false;
}

int32_t kovac_host_stat(const uint8_t *path, size_t path_len, int32_t fd, int64_t *out, size_t out_len) {
    if (out_len < 7) return EINVAL;
    HANDLE h = kova_handle(fd);
    int32_t err = 0;
    if (fd < 0) {
        struct kova_path *const p = kovac_host_path(path, path_len, &err);
        if (p == NULL) return err;
        const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.links = fd == -2 ? KOVA_LINK_ITSELF : KOVA_LINKS_FOLLOWED});
        err = NT_SUCCESS(s) ? 0 : kovac_host_errno_path(s, p);
        free(p);
        if (err != 0) return err;
    }
    struct kova_facts f;
    struct kova_identity id = {0};
    err = kovac_host_errno_code_of(kova_facts(h, &f));
    if (err == 0 && f.kind != 4) err = kovac_host_errno_code_of(kova_identity(h, &id));
    if (err == 0 && fd == -2 && (f.kind == 3 || !kovac_host_local(h))) err = ENOTSUP;
    if (fd < 0) CloseHandle(h);
    if (err != 0) return err;
    static const int64_t kinds[] = {[1] = 5, [2] = 2, [3] = 4, [4] = 10};
    uint32_t nanos;
    out[0] = kinds[f.kind];
    out[1] = (int64_t)kova_identity_inode(&id);
    out[2] = f.all.EndOfFile.QuadPart;
    out[3] = kova_time_from(f.all.LastWriteTime, &nanos);
    out[4] = nanos;
    out[5] = kova_time_from(f.all.ChangeTime, &nanos);
    out[6] = nanos;
    if (out_len >= 8) out[7] = (int64_t)id.volume;
    return 0;
}
