// Files, directories, links and the environment on Windows (`os/sys.h`, "Subjects an OS may lack").
//
// An open file is its handle's low 32 bits, all that count of one (`kova_handle`). Windows reuses a closed handle's
// number at once, as POSIX does a descriptor's, so the same holds here: an open file is its owner's to close, and who
// reads or waits on it has it borrowed. Work that a stopped task leaves on a helper has a handle of its own.
//
// Two things POSIX has and Windows doesn't. A name can't be renamed over or removed while a program that doesn't
// share that has it open, nor while it runs as a program: `PermissionDenied`. Nor can a directory be renamed while
// anything in it is open.

// ── The environment ─────────────────────────────────────────────────────────────────────────

// The variable `name`, whose case Windows doesn't look at, into `*out` unless that is NULL; false where it isn't set.
// A name that is empty or holds `=` never is.
static bool kova_env(kova_string name, kova_string *out, const char *at) {
    if (name.len == 0 || name.len > KOVA_PATH_MAX || memchr(name.ptr, '=', name.len) != NULL) return false;
    wchar_t *const wide = kova_alloc((name.len + 1) * sizeof *wide, at);
    wchar_t none;
    DWORD room = kova_wide_units(name.ptr, name.len, wide, name.len + 1) == SIZE_MAX ? 0 : GetEnvironmentVariableW(wide, &none, 0);
    const bool found = room != 0;
    while (found && out != NULL) {
        wchar_t *const value = kova_alloc(room * sizeof *value, at);
        const DWORD n = GetEnvironmentVariableW(wide, value, room);
        if (n < room) {
            const size_t size = kova_wide_bytes(value, n, NULL);
            uint8_t *const text = kova_alloc(size + 1, at);
            kova_wide_bytes(value, n, text);
            text[size] = 0;
            *out = (kova_string){text, size, size + 1};
        }
        free(value);
        if (n < room) break;
        room = n;
    }
    free(wide);
    return found;
}

KOVA_RT bool kova_native_os_has_env(const kova_string *name, const char *at) {
    return kova_env(*name, NULL, at);
}

KOVA_RT void kova_native_os_env_into(kova_string *out, const kova_string *name, const char *at) {
    if (!kova_env(*name, out, at)) *out = kova_clone_string(KOVA_STRING("", 0), at);
}

// A listing reads every variable, from the first on, on one thread, which keeps a copy of them as bytes until it is past
// the last. Windows keeps each drive's own directory among them, as `=C:`: names nothing reads.
static _Thread_local uint8_t *kova_env_copy;

KOVA_SYS uint8_t kova_real_env_at(size_t i, kova_string *name, kova_string *value) {
    if (i == 0 || kova_env_copy == NULL) {
        wchar_t *const all = GetEnvironmentStringsW();
        if (all == NULL) return 2;
        size_t n = 0;
        while (all[n] != 0) n += wcslen(all + n) + 1;
        free(kova_env_copy);
        const size_t size = kova_wide_bytes(all, n, NULL);
        kova_env_copy = kova_alloc(size + 1, "the environment");
        kova_wide_bytes(all, n, kova_env_copy);
        kova_env_copy[size] = 0;
        FreeEnvironmentStringsW(all);
    }
    const char *e = (const char *)kova_env_copy;
    for (; i > 0 && *e != 0; i--) e += strlen(e) + 1;
    if (*e == 0) {
        free(kova_env_copy);
        kova_env_copy = NULL;
        return 2;
    }
    const char *const eq = strchr(e, '=');
    if (eq == NULL || eq == e) return 1;
    *name = KOVA_STRING(e, (size_t)(eq - e));
    *value = KOVA_STRING(eq + 1, strlen(eq + 1));
    return 0;
}

// ── What is at a handle ─────────────────────────────────────────────────────────────────────

// Where the next read or write of a file is. Windows keeps that only for a handle whose every call it makes wait for
// the one before, and moves it with a read at an offset too. So a file is open for overlapped calls, and its place is
// here, by its handle: a multiple of 4, of at most 2^24 in a process. Only the file's owner moves it.
#define KOVA_PLACES ((size_t)4096)
static uint64_t *kova_file_places[KOVA_PLACES];

static uint64_t *kova_place(int32_t fd) {
    const size_t i = (uint32_t)fd / 4, row = i / KOVA_PLACES;
    if (row >= KOVA_PLACES) kova_panic("Windows gave a handle past those it documents", NULL);
    uint64_t *places = __atomic_load_n(&kova_file_places[row], __ATOMIC_ACQUIRE);
    if (places == NULL) {
        uint64_t *const made = kova_sys_map(KOVA_PLACES * sizeof *made, 1);
        if (made == NULL) kova_panic("out of memory", NULL);
        if (__atomic_compare_exchange_n(&kova_file_places[row], &places, made, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) places = made;
        else kova_sys_unmap(made, KOVA_PLACES * sizeof *made);
    }
    return &places[i % KOVA_PLACES];
}

static int32_t kova_file_new(HANDLE h) {
    const int32_t fd = (int32_t)(intptr_t)h;
    *kova_place(fd) = 0;
    return fd;
}

// The open file `h` again, for more than it was opened for; not one whose last name is gone.
static uint8_t kova_open_again(HANDLE *out, HANDLE h, ACCESS_MASK access) {
    const NTSTATUS s = kova_nt_open(out, NULL, (struct kova_opening){.in = h, .at = L"", .access = access, .links = KOVA_LINK_ITSELF});
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

// The handle of an open file, a pipe or, below 3, a standard stream, which the program may have none for: NULL. C may put
// another in a stream's place at any time, so it is asked for each time.
static HANDLE kova_file_handle(int32_t fd) {
    if (fd >= 3) return kova_handle(fd);
    const HANDLE h = GetStdHandle(fd == 0 ? STD_INPUT_HANDLE : fd == 1 ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE);
    return fd < 0 || h == INVALID_HANDLE_VALUE ? NULL : h;
}

// The kinds are `fs::Kind`'s: 1 a file, 2 a directory, 3 a link, 4 another. A junction is a link too. Of the other
// marks a file can have for a driver to read, those of a socket, of Linux's own special files and of what stands for something
// else, as a link of Linux's does, make another; any other is a file's whose bytes are kept elsewhere, as in OneDrive.
static uint8_t kova_kind(DWORD attributes, DWORD tag) {
    if (attributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        if (tag == (DWORD)IO_REPARSE_TAG_SYMLINK || tag == (DWORD)IO_REPARSE_TAG_MOUNT_POINT) return 3;
        if (IsReparseTagNameSurrogate(tag) || tag == (DWORD)IO_REPARSE_TAG_AF_UNIX || (tag >= 0x80000024 && tag <= 0x80000026)) return 4;
    }
    return attributes & FILE_ATTRIBUTE_DIRECTORY ? 2 : 1;
}

struct kova_facts {
    uint8_t kind;
    uint32_t mode;
    FILE_NETWORK_OPEN_INFORMATION all; // zeroes for a device or a pipe
};

static uint8_t kova_facts(HANDLE h, struct kova_facts *f) {
    IO_STATUS_BLOCK io;
    *f = (struct kova_facts){.kind = 4, .mode = 0666};
    const NTSTATUS s = NtQueryInformationFile(h, &io, &f->all, sizeof f->all, FileNetworkOpenInformation);
    if (!NT_SUCCESS(s)) {
        SetLastError(0);
        const DWORD type = GetFileType(h);
        f->all = (FILE_NETWORK_OPEN_INFORMATION){0};
        return type == FILE_TYPE_CHAR || type == FILE_TYPE_PIPE ? 0 : kova_status_failure(s);
    }
    FILE_ATTRIBUTE_TAG_INFORMATION tag = {0};
    if (f->all.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
        (void)NtQueryInformationFile(h, &io, &tag, sizeof tag, FileAttributeTagInformation);
    f->kind = GetFileType(h) == FILE_TYPE_DISK ? kova_kind(f->all.FileAttributes, tag.ReparseTag) : 4;
    f->mode = f->kind == 2 || f->kind == 3 ? 0777 : f->all.FileAttributes & FILE_ATTRIBUTE_READONLY ? 0444 : 0666;
    return 0;
}

// Windows counts 100 ns from 1601, 11,644,473,600 s before 1970.
#define KOVA_1601 INT64_C(11644473600)

static int64_t kova_time_from(LARGE_INTEGER t, uint32_t *nanos) {
    int64_t seconds = t.QuadPart / 10000000, rest = t.QuadPart % 10000000;
    if (rest < 0) seconds--, rest += 10000000;
    *nanos = (uint32_t)rest * 100;
    return seconds - KOVA_1601;
}

// A time past what Windows can hold is the end of it, as on Linux: 0 there means no change, and less than that too.
static LARGE_INTEGER kova_time_to(int64_t seconds, uint32_t nanos) {
    if (seconds < -KOVA_1601) return (LARGE_INTEGER){.QuadPart = 1};
    if (seconds >= INT64_MAX / 10000000 - KOVA_1601) return (LARGE_INTEGER){.QuadPart = INT64_MAX};
    const int64_t t = (seconds + KOVA_1601) * 10000000 + nanos / 100;
    return (LARGE_INTEGER){.QuadPart = t == 0 ? 1 : t};
}

// Which file it is: a volume and a number there, of 128 bits, whose upper half NTFS leaves 0.
struct kova_identity {
    uint64_t volume, low, high;
};

static uint8_t kova_identity(HANDLE h, struct kova_identity *id) {
    FILE_ID_INFO all;
    if (GetFileInformationByHandleEx(h, FileIdInfo, &all, sizeof all)) {
        id->volume = all.VolumeSerialNumber;
        memcpy(&id->low, all.FileId.Identifier, 8);
        memcpy(&id->high, all.FileId.Identifier + 8, 8);
        return 0;
    }
    BY_HANDLE_FILE_INFORMATION old;
    if (!GetFileInformationByHandle(h, &old)) return kova_os_failure((kova_sys_error)GetLastError());
    *id = (struct kova_identity){old.dwVolumeSerialNumber, (uint64_t)old.nFileIndexHigh << 32 | old.nFileIndexLow, 0};
    return 0;
}

static bool kova_identity_same(const struct kova_identity *a, const struct kova_identity *b) {
    return a->volume == b->volume && a->low == b->low && a->high == b->high;
}

// An inode's 64 bits. ReFS' two halves are small numbers, so two of its files are as good as never one here.
static uint64_t kova_identity_inode(const struct kova_identity *id) {
    return id->low + id->high * UINT64_C(0x9e3779b97f4a7c15);
}

static uint32_t kova_volume_flags(HANDLE h) {
    DWORD flags = 0;
    return GetVolumeInformationByHandleW(h, NULL, 0, NULL, NULL, &flags, NULL, 0) ? flags : 0;
}

// The target of the link `h`, which was opened itself, as a path of Kova's into `*out`: 0, or the failure, 5 where it is
// no link.
static uint8_t kova_link_target(HANDLE h, kova_string *out, const char *at) {
    // `REPARSE_DATA_BUFFER`, which the headers leave to a driver's.
    struct {
        uint32_t tag;
        uint16_t size, reserved, target_at, target_size, shown_at, shown_size;
        uint8_t rest[MAXIMUM_REPARSE_DATA_BUFFER_SIZE];
    } *const link = kova_alloc(sizeof *link, at);
    _Static_assert(offsetof(typeof(*link), rest) == 16, "a link's fields");
    IO_STATUS_BLOCK io;
    const NTSTATUS s = NtFsControlFile(h, NULL, NULL, NULL, &io, 0x000900a8, NULL, 0, link, MAXIMUM_REPARSE_DATA_BUFFER_SIZE); // `FSCTL_GET_REPARSE_POINT`
    const bool symlink = NT_SUCCESS(s) && link->tag == (DWORD)IO_REPARSE_TAG_SYMLINK;
    uint8_t failure = 0;
    if ((uint32_t)s == 0xc0000275 || (NT_SUCCESS(s) && !symlink && link->tag != (DWORD)IO_REPARSE_TAG_MOUNT_POINT)) { // `STATUS_NOT_A_REPARSE_POINT`
        failure = 5;
    } else if (!NT_SUCCESS(s)) {
        failure = kova_status_unknown(s) ? 5 : kova_status_failure(s);
    } else {
        // The one written for people is as it was given; a junction may have none.
        const bool shown = link->shown_size != 0;
        const size_t from = (symlink ? 4u : 0u) + (shown ? link->shown_at : link->target_at), size = shown ? link->shown_size : link->target_size;
        if (from + size > sizeof link->rest) failure = 4;
        else kova_path_text(out, (void *)(link->rest + from), size / sizeof(wchar_t), at);
    }
    free(link);
    return failure;
}

// The path of what `h` has open as Windows has it, by `free`: with every link before its last name and `subst` resolved, and each
// name in the case the disk has it in. A volume without a drive goes by its number, `\??\Volume{…}\`. NULL: the failure.
static struct kova_path *kova_final_path(HANDLE h, uint8_t *failure, const char *at) {
    DWORD how = VOLUME_NAME_DOS;
    for (DWORD room = MAX_PATH;;) {
        struct kova_path *const p = kova_alloc(sizeof *p + room * sizeof(wchar_t), at);
        const DWORD n = GetFinalPathNameByHandleW(h, p->at, room, how);
        if (n != 0 && n < room) {
            p->at[1] = '?'; // Win32 says `\\?\`
            size_t root = 4;
            for (int names = _wcsnicmp(p->at + 4, L"UNC\\", 4) == 0 ? 3 : 1; names > 0 && root < n;) names -= p->at[root++] == '\\';
            p->units = n, p->root = root, p->dir = false, p->literal = false;
            return p;
        }
        const DWORD e = GetLastError();
        free(p);
        if (n != 0) room = n + 1;
        else if (e == ERROR_PATH_NOT_FOUND && how == VOLUME_NAME_DOS) how = VOLUME_NAME_GUID;
        else {
            *failure = kova_os_failure((kova_sys_error)e);
            return NULL;
        }
    }
}

// Whether the directories that `a` and `b` are in are one, or neither is there.
static bool kova_path_beside(const struct kova_path *a, const struct kova_path *b) {
    const struct kova_path *const paths[2] = {a, b};
    struct kova_identity id[2] = {{0}, {0}};
    bool there[2];
    for (int i = 0; i < 2; i++) {
        HANDLE h;
        there[i] = NT_SUCCESS(kova_path_open(&h, paths[i], kova_path_above(paths[i], paths[i]->units), (struct kova_opening){.options = FILE_DIRECTORY_FILE}));
        if (!there[i]) continue;
        there[i] = kova_identity(h, &id[i]) == 0;
        CloseHandle(h);
    }
    return there[0] == there[1] && kova_identity_same(&id[0], &id[1]);
}

// Where the link at the last name of `p` leads, as a path; NULL where no link is there, or with the failure. Windows says it
// where something is there. Else it is read by hand, and a `..` in it goes from the link's place on the path where a junction led
// to it, and from its place on the disk where a link did: where the two differ, it leads to nothing, 5, rather than to a wrong file.
// What Windows won't let this process follow isn't followed by hand either.
static struct kova_path *kova_path_follow(const struct kova_path *p, uint8_t *failure, const char *at) {
    HANDLE h, there;
    *failure = 0;
    if (p->dir || p->literal || !NT_SUCCESS(kova_path_open(&h, p, p->units, (struct kova_opening){.links = KOVA_LINK_ITSELF}))) return NULL;
    struct kova_facts f;
    kova_string target = KOVA_STRING("", 0);
    struct kova_path *to = NULL;
    *failure = kova_facts(h, &f);
    if (*failure == 0 && f.kind == 3) {
        const NTSTATUS followed = kova_path_open(&there, p, p->units, (struct kova_opening){.links = KOVA_LINKS_FOLLOWED});
        if (NT_SUCCESS(followed)) {
            to = kova_final_path(there, failure, at);
            CloseHandle(there);
        } else {
            *failure = followed == KOVA_STATUS_LINK_DENIED ? kova_status_failure(followed) : kova_link_target(h, &target, at);
            struct kova_path *const disk = *failure == 0 ? kova_final_path(h, failure, at) : NULL;
            if (disk != NULL) to = kova_path_job(0, target, p, kova_path_above(p, p->units), failure, at);
            struct kova_path *const other = to == NULL ? NULL : kova_path_job(0, target, disk, kova_path_above(disk, disk->units), failure, at);
            if (other != NULL && !kova_path_beside(to, other)) *failure = 5;
            if (*failure != 0) {
                free(to);
                to = NULL;
            }
            free(other);
            free(disk);
        }
    }
    CloseHandle(h);
    kova_drop_string(&target);
    return to;
}

// ── Opening ─────────────────────────────────────────────────────────────────────────────────

static uint8_t kova_disk_until(struct kova_disk_owned *job, const struct kova_stop *stop, const char *at); // `os/disk.h`

struct kova_open_result {
    int32_t fd; // or the failure, negative
    uint8_t read_kind;
    uint64_t dev, ino; // for a lock: two names of one file
};

static struct kova_open_result kova_open_failed(uint8_t failure) {
    return (struct kova_open_result){.fd = -(int32_t)failure};
}

// What an open of a file finds at a path that is spelled as a directory: 8, a directory, which it would also have to be
// to make one; 9, something else; or that nothing is there.
static uint8_t kova_named_dir(const struct kova_path *p, bool creates) {
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
    if (NT_SUCCESS(s)) CloseHandle(h);
    return NT_SUCCESS(s) || (creates && (s == KOVA_STATUS_NAME_NOT_FOUND || s == KOVA_STATUS_NOT_A_DIRECTORY)) ? 8 : kova_path_failure(s, p);
}

static NTSTATUS kova_set_size(HANDLE h, uint64_t size) {
    FILE_END_OF_FILE_INFORMATION end = {.EndOfFile.QuadPart = (int64_t)size};
    IO_STATUS_BLOCK io;
    return NtSetInformationFile(h, &io, &end, sizeof end, FileEndOfFileInformation);
}

// What `os::open`'s `how` is as `os/posix/files.h` says: 0 to read; to write, emptied (1), at its end (2) or new (3); both
// (4, 5); and a lock's file. Emptied after the open: Windows' own form of that refuses a hidden file.
#define KOVA_LINK_HOPS 40
static uint8_t kova_chmod_rules(HANDLE h, uint32_t mode, bool dir, const char *at);
static uint8_t kova_removed(HANDLE h);

// Gives the file `h`, just made as this user's alone, the rules of `mode`, or removes it: 0, or the failure.
static uint8_t kova_made_rules(HANDLE h, uint32_t mode, const char *at) {
    const bool closed = kova_mode_ceiling(mode) == KOVA_PRIVATE;
    // What nobody would keep to is no success.
    const uint8_t failure = kova_keeps_rules(h) ? (closed ? 0 : kova_chmod_rules(h, mode, false, at)) : closed ? 4 : 0;
    HANDLE again;
    if (failure != 0 && kova_open_again(&again, h, DELETE) == 0) {
        (void)kova_removed(again);
        CloseHandle(again);
    }
    return failure;
}

static struct kova_open_result kova_open_path(const struct kova_path *p, uint8_t how, uint32_t mode, unsigned hops) {
    const char *const at = "a file's access rules";
    const bool random = how == KOVA_OPEN_RANDOM_FAIL || how == KOVA_OPEN_RANDOM_CREATE, lock = how == KOVA_OPEN_LOCK;
    const bool creates = how != 0 && how != KOVA_OPEN_RANDOM_FAIL;
    if (p->dir) return kova_open_failed(kova_named_dir(p, creates));
    // A new file with rules of its own is made as this user's alone, and given them once it is there: a link at its name may have
    // led to another folder, whose rules they come of.
    const bool ruled = creates && !p->literal && kova_mode_ceiling(mode) != KOVA_AS_FOLDER;
    struct kova_rules rules = {0};
    if (ruled && !kova_rules_private(&rules, kova_user_sid(&rules.user), false)) return kova_open_failed(kova_os_failure((kova_sys_error)GetLastError()));
    HANDLE h;
    bool made;
    const NTSTATUS s = kova_nt_open(&h, &made, (struct kova_opening){
        .at = p->at, .units = p->units, .overlapped = true, .options = FILE_NON_DIRECTORY_FILE,
        .access = how == 0 ? FILE_READ_DATA : random || lock ? FILE_READ_DATA | FILE_WRITE_DATA : how == 2 ? FILE_APPEND_DATA : FILE_WRITE_DATA,
        .how = !creates ? FILE_OPEN : how == 3 ? FILE_CREATE : FILE_OPEN_IF,
        .links = how == 3 ? KOVA_LINK_ITSELF : KOVA_LINKS_FOLLOWED,
        .attributes = creates ? kova_mode_attributes(mode) : 0, .rules = rules.sd});
    if (!NT_SUCCESS(s)) {
        // Windows says little of where a link led it: whether a name on that way is a file's, or that its target, `x/`, asks
        // for a directory. So the open is made again by the target's own path, which fails as that does.
        uint8_t failure = 0;
        struct kova_path *const to = how == 3 || hops == KOVA_LINK_HOPS || (uint32_t)s == 0xc0000280 ? NULL : kova_path_follow(p, &failure, at); // `STATUS_REPARSE_POINT_NOT_RESOLVED`
        if (to == NULL) return kova_open_failed(failure != 0 ? failure : kova_path_failure(s, p));
        const struct kova_open_result result = kova_open_path(to, how, mode, hops + 1);
        free(to);
        return result;
    }
    struct kova_open_result result = {0};
    const bool disk = GetFileType(h) == FILE_TYPE_DISK;
    uint8_t failure = random && !disk ? 4 : made && ruled ? kova_made_rules(h, mode, at) : 0;
    if (failure != 0) {
        // Nothing more is asked of it.
    } else if (how == 1 && !made && disk) {
        const NTSTATUS cut = kova_set_size(h, 0);
        if (!NT_SUCCESS(cut)) failure = kova_status_failure(cut);
    } else if (lock) {
        struct kova_identity id = {0};
        failure = kova_identity(h, &id);
        result.dev = id.volume;
        result.ino = kova_identity_inode(&id);
    } else if (how == 0 && disk) {
        LARGE_INTEGER size;
        // Room for the bytes, the NUL, and the read that finds the end.
        if (GetFileSizeEx(h, &size) && size.QuadPart > 0)
            result.read_kind = size.QuadPart <= KOVA_READ_ALL_INITIAL_CAP - 2 ? KOVA_READ_SMALL_REGULAR : KOVA_READ_REGULAR;
    }
    if (failure != 0) {
        CloseHandle(h);
        return kova_open_failed(failure);
    }
    result.fd = kova_file_new(h);
    return result;
}

// An entry of the open directory `in`, never through a link at its name; or, where that is NULL, a path's.
static struct kova_open_result kova_open_entry(HANDLE in, const struct kova_path *p, uint8_t how) {
    const bool dir = how == KOVA_OPEN_DIR, writer = how == KOVA_OPEN_ENTRY_WRITER, create = how == KOVA_OPEN_CREATE_LOCK;
    HANDLE h;
    const NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){
        .in = in, .at = p->at, .units = p->units, .overlapped = !dir,
        .access = dir ? FILE_LIST_DIRECTORY | FILE_TRAVERSE : writer ? FILE_WRITE_DATA : create ? FILE_READ_DATA | FILE_WRITE_DATA : FILE_READ_DATA,
        .how = writer ? FILE_CREATE : create ? FILE_OPEN_IF : FILE_OPEN,
        .options = dir || p->dir ? FILE_DIRECTORY_FILE : how == KOVA_OPEN_ENTRY_LOCK ? 0 : FILE_NON_DIRECTORY_FILE,
        .links = writer ? KOVA_LINK_ITSELF : in == NULL ? KOVA_LINKS_FOLLOWED : KOVA_LINK_REFUSED});
    if (!NT_SUCCESS(s)) {
        uint8_t failure = dir && s == KOVA_STATUS_LINK_MET ? 9 : kova_path_failure(s, p);
        // A junction, or a link made for a directory, is one to Windows before it is a link.
        if (failure == 8 && in != NULL && NT_SUCCESS(kova_nt_open(&h, NULL, (struct kova_opening){.in = in, .at = p->at, .units = p->units, .links = KOVA_LINK_ITSELF}))) {
            struct kova_facts f;
            if (kova_facts(h, &f) == 0 && f.kind == 3) failure = 4;
            CloseHandle(h);
        }
        return kova_open_failed(failure);
    }
    struct kova_identity id = {0};
    uint8_t failure = 0;
    if (!dir && GetFileType(h) != FILE_TYPE_DISK) failure = 4;
    else if (how >= KOVA_OPEN_ENTRY_LOCK) failure = kova_identity(h, &id);
    if (failure != 0) {
        CloseHandle(h);
        return kova_open_failed(failure);
    }
    return (struct kova_open_result){.fd = kova_file_new(h), .dev = id.volume, .ino = kova_identity_inode(&id)};
}

struct kova_open_job {
    struct kova_disk_owned work;
    uint8_t how;
    uint32_t mode;
    struct kova_open_result result;
    HANDLE in;
    bool close_in;
}; // its path after it

// The directory as the job has it: a handle of the job's own where a stop can leave it behind, since the caller may then
// close its own. False with the failure.
static bool kova_open_parent(int32_t parent, const struct kova_stop *stop, HANDLE *in, bool *close_in, uint8_t *failure) {
    *in = parent < 0 ? NULL : kova_handle(parent);
    *close_in = false;
    if (*in == NULL || stop == NULL) return true;
    *close_in = DuplicateHandle(GetCurrentProcess(), *in, GetCurrentProcess(), in, 0, FALSE, DUPLICATE_SAME_ACCESS);
    if (!*close_in) *failure = kova_os_failure((kova_sys_error)GetLastError());
    return *close_in;
}

static void kova_open_run(void *data) {
    struct kova_open_job *job = data;
    const struct kova_path *const p = (const struct kova_path *)(job + 1);
    job->result = job->how >= KOVA_OPEN_DIR ? kova_open_entry(job->in, p, job->how) : kova_open_path(p, job->how, job->mode, 0);
}

static void kova_open_discard(void *data) {
    struct kova_open_job *job = data;
    if (job->result.fd >= 0) CloseHandle(kova_handle(job->result.fd));
    if (job->close_in) CloseHandle(job->in);
    free(job);
}

// `parent`: an open directory, or -1 for a path.
static struct kova_open_result kova_open_until(const struct kova_stop *stop, kova_string path, int32_t parent, uint8_t how, uint32_t mode, const char *at) {
    uint8_t failure = 4;
    struct kova_open_job *job = parent < 0 ? kova_path_job(sizeof *job, path, NULL, 0, &failure, at) : kova_entry_job(sizeof *job, path, at);
    if (job == NULL) return kova_open_failed(failure);
    *job = (struct kova_open_job){.work = {.run = kova_open_run, .discard = kova_open_discard}, .how = how, .mode = mode, .result.fd = -1};
    if (!kova_open_parent(parent, stop, &job->in, &job->close_in, &failure)) {
        free(job);
        return kova_open_failed(failure);
    }
    const uint8_t stopped = kova_disk_until(&job->work, stop, at);
    if (stopped != 0) return kova_open_failed(stopped);
    const struct kova_open_result result = job->result;
    job->result.fd = -1;
    kova_open_discard(job);
    return result;
}

KOVA_RT int32_t kova_native_os_open(void *stop, const kova_string *path, uint8_t how, uint32_t mode, uint8_t *read_kind, const char *at) {
    const struct kova_open_result result = kova_open_until(stop, *path, -1, how, mode, at);
    *read_kind = result.read_kind;
    return result.fd;
}

KOVA_RT int32_t kova_native_os_open_entry(void *world, void *stop, int32_t parent, const kova_string *name, uint8_t how, const char *at) {
    if (world != NULL || how > 2) return -4;
    // Exclusive creation must say whether it made the name, so no stop leaves it behind.
    return kova_open_until(how == 2 ? NULL : stop, *name, parent, KOVA_OPEN_DIR + how, 0666, at).fd;
}

// ── Asking ──────────────────────────────────────────────────────────────────────────────────

// Windows keeps no `$PWD`: this is its own answer.
KOVA_RT uint8_t kova_os_cwd(kova_string *out, const char *at) {
    wchar_t *const cwd = kova_wide_cwd(at);
    kova_path_text(out, cwd, wcslen(cwd), at);
    free(cwd);
    return 0;
}

KOVA_RT uint8_t kova_native_os_realpath(const kova_string *path, kova_string *out, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.options = p->dir ? FILE_DIRECTORY_FILE : 0});
    free(p);
    if (!NT_SUCCESS(s)) return s == KOVA_STATUS_NOT_A_DIRECTORY ? 5 : kova_status_failure(s);
    struct kova_path *const real = kova_final_path(h, &failure, at);
    CloseHandle(h);
    if (real == NULL) return failure;
    kova_path_text(out, real->at, real->units, at);
    free(real);
    return 0;
}

KOVA_RT uint8_t kova_native_os_stat(const kova_string *path, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){
        .options = p->dir ? FILE_DIRECTORY_FILE : 0, .links = follow || p->dir ? KOVA_LINKS_FOLLOWED : KOVA_LINK_ITSELF});
    free(p);
    if (!NT_SUCCESS(s)) return s == KOVA_STATUS_NOT_A_DIRECTORY ? 5 : kova_status_failure(s);
    struct kova_facts f;
    failure = kova_facts(h, &f);
    uint64_t bytes = (uint64_t)f.all.EndOfFile.QuadPart;
    if (failure == 0 && f.kind == 3) {
        kova_string target = KOVA_STRING("", 0);
        if (kova_link_target(h, &target, at) == 0) bytes = target.len;
        kova_drop_string(&target);
    }
    CloseHandle(h);
    if (failure != 0) return failure;
    *kind = f.kind;
    *size = bytes;
    *mode = f.mode;
    *seconds = kova_time_from(f.all.LastWriteTime, nanos);
    return 0;
}

KOVA_RT uint8_t kova_os_file_snapshot(void *world, int32_t fd, uint64_t *dev, uint64_t *ino, uint64_t *size,
                                      int64_t *atime, uint32_t *ananos, int64_t *mtime, uint32_t *mnanos,
                                      int64_t *ctime, uint32_t *cnanos, const char *at) {
    (void)at;
    if (world != NULL) return 4;
    struct kova_facts f;
    struct kova_identity id;
    uint8_t failure = kova_facts(kova_handle(fd), &f);
    if (failure == 0) failure = kova_identity(kova_handle(fd), &id);
    if (failure != 0) return failure;
    *dev = id.volume;
    *ino = kova_identity_inode(&id);
    *size = (uint64_t)f.all.EndOfFile.QuadPart;
    *atime = kova_time_from(f.all.LastAccessTime, ananos);
    *mtime = kova_time_from(f.all.LastWriteTime, mnanos);
    *ctime = kova_time_from(f.all.ChangeTime, cnanos);
    return 0;
}

// Sets what isn't 0 of a file's times and attributes.
static uint8_t kova_set_basic(HANDLE h, FILE_BASIC_INFORMATION facts) {
    IO_STATUS_BLOCK io;
    const NTSTATUS s = NtSetInformationFile(h, &io, &facts, sizeof facts, FileBasicInformation);
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

KOVA_RT uint8_t kova_os_file_touch_atime(void *world, int32_t fd, const char *at) {
    (void)at;
    if (world != NULL) return 4;
    HANDLE h;
    uint8_t failure = kova_open_again(&h, kova_handle(fd), FILE_WRITE_ATTRIBUTES);
    if (failure != 0) return failure;
    int64_t seconds;
    const uint32_t nanos = kova_sys_wall(&seconds);
    failure = kova_set_basic(h, (FILE_BASIC_INFORMATION){.LastAccessTime = kova_time_to(seconds, nanos)});
    CloseHandle(h);
    return failure;
}

// ── Listing ─────────────────────────────────────────────────────────────────────────────────

// The names in the directory `h`, opened to list it and not listed yet, but `.` and `..`, and their kinds: 0, or the
// failure, with nothing kept.
static uint8_t kova_dir_names(HANDLE h, struct kova_dir_name **names, size_t *count, const char *at) {
    enum { ROOM = 32 << 10 };
    uint8_t *const some = kova_alloc(ROOM, at);
    struct kova_dir_name *items = NULL;
    size_t n = 0, cap = 0;
    while (GetFileInformationByHandleEx(h, FileFullDirectoryInfo, some, ROOM)) {
        for (const uint8_t *next = some;;) {
            const FILE_FULL_DIR_INFO *const e = (const void *)next;
            const size_t units = e->FileNameLength / sizeof(wchar_t);
            if (!kova_name_dots(e->FileName, units)) {
                if (n == cap) {
                    cap = cap == 0 ? 16 : cap * 2;
                    items = kova_resize(items, cap, sizeof *items, at);
                }
                const size_t size = kova_wide_bytes(e->FileName, units, NULL);
                uint8_t *const name = kova_alloc(size + 1, at);
                kova_wide_bytes(e->FileName, units, name);
                name[size] = 0;
                // The field for extended attributes has the mark of a link's kind.
                items[n++] = (struct kova_dir_name){{name, size, size + 1}, kova_kind(e->FileAttributes, e->EaSize)};
            }
            if (e->NextEntryOffset == 0) break;
            next += e->NextEntryOffset;
        }
    }
    const DWORD e = GetLastError();
    free(some);
    // The second: a drive's root with nothing in it, which has no `.` either.
    if (e != ERROR_NO_MORE_FILES && e != ERROR_FILE_NOT_FOUND) {
        kova_dir_names_free(items, n);
        return kova_os_failure((kova_sys_error)e);
    }
    if (n > 1) qsort(items, n, sizeof *items, kova_dir_name_order);
    *names = items;
    *count = n;
    return 0;
}

// What the open directory `h` holds, as `os/posix/files.h` packs a listing, and closes it.
static uint8_t kova_readdir_open(HANDLE h, kova_string *out, const char *at) {
    struct kova_dir_name *names;
    size_t count;
    const uint8_t failure = kova_dir_names(h, &names, &count, at);
    CloseHandle(h);
    if (failure != 0) return failure;
    struct kova_bytes packed = {0};
    for (size_t i = 0; i < count; i++) {
        kova_putc(&packed, (char)names[i].kind);
        kova_put(&packed, names[i].name.ptr, names[i].name.len);
        kova_putc(&packed, 0);
    }
    kova_dir_names_free(names, count);
    kova_drop_string(out);
    *out = kova_bytes_string(packed);
    return 0;
}

KOVA_RT uint8_t kova_native_os_readdir(const kova_string *path, kova_string *out, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_LIST_DIRECTORY, .options = FILE_DIRECTORY_FILE});
    free(p);
    return NT_SUCCESS(s) ? kova_readdir_open(h, out, at) : kova_status_failure(s);
}

// The directory is opened again: two listings by one handle would share their place in it.
KOVA_RT uint8_t kova_native_os_readdir_entry(int32_t parent, kova_string *out, const char *at) {
    HANDLE h;
    const uint8_t failure = kova_open_again(&h, kova_handle(parent), FILE_LIST_DIRECTORY);
    return failure != 0 ? failure : kova_readdir_open(h, out, at);
}

struct kova_walk_job {
    struct kova_disk_owned work;
    HANDLE in;
    bool close_in;
    HANDLE dir;
    struct kova_dir_name *names;
    size_t count;
    uint8_t failure;
}; // its path after it

static void kova_walk_dir_discard(void *data) {
    struct kova_walk_job *job = data;
    if (job->close_in) CloseHandle(job->in);
    if (job->dir != NULL) CloseHandle(job->dir);
    kova_dir_names_free(job->names, job->count);
    free(job);
}

static void kova_walk_dir_run(void *data) {
    struct kova_walk_job *job = data;
    const struct kova_path *const p = (const struct kova_path *)(job + 1);
    const NTSTATUS s = kova_nt_open(&job->dir, NULL, (struct kova_opening){
        .in = job->in, .at = p->at, .units = p->units, .access = FILE_LIST_DIRECTORY | FILE_TRAVERSE, .options = FILE_DIRECTORY_FILE,
        .links = job->in == NULL ? KOVA_LINKS_FOLLOWED : KOVA_LINK_REFUSED});
    if (!NT_SUCCESS(s)) {
        job->dir = NULL;
        job->failure = s == KOVA_STATUS_LINK_MET ? 9 : kova_path_failure(s, p);
        return;
    }
#ifdef KOVA_CHECKED_HEAP
    const char *site = kova_heap_snapshot_site;
#else
    const char *site = "a directory snapshot";
#endif
    job->failure = kova_dir_names(job->dir, &job->names, &job->count, site);
    if (job->failure == 0) return;
    CloseHandle(job->dir);
    job->dir = NULL;
}

KOVA_SYS uint8_t kova_walk_real_dir(struct kova_walk_dir *level, kova_string name, const struct kova_stop *stop, const char *at) {
    uint8_t failure = 4;
    const int32_t parent = level->parent == NULL ? -1 : (int32_t)(intptr_t)level->parent->dir;
    struct kova_walk_job *job = parent < 0 ? kova_path_job(sizeof *job, name, NULL, 0, &failure, at) : kova_entry_job(sizeof *job, name, at);
    if (job == NULL) return failure;
    *job = (struct kova_walk_job){.work = {.run = kova_walk_dir_run, .discard = kova_walk_dir_discard}};
    // A stop drops the whole walk, its open directories with it.
    if (!kova_open_parent(parent, stop, &job->in, &job->close_in, &failure)) {
        free(job);
        return failure;
    }
    const uint8_t stopped = kova_disk_until(&job->work, stop, at);
    if (stopped != 0) return stopped;
    failure = job->failure;
    level->dir = job->dir;
    level->names = job->names;
    level->count = job->count;
#ifdef KOVA_CHECKED_HEAP
    if (kova_heap_on) {
        kova_heap_job_block(level->names, false);
        for (size_t i = 0; i < level->count; i++) kova_heap_job_block((void *)level->names[i].name.ptr, false);
    }
#endif
    if (job->close_in) CloseHandle(job->in);
    free(job);
    return failure;
}

KOVA_SYS void kova_walk_real_close(struct kova_walk_dir *level) {
    if (level->dir != NULL) CloseHandle(level->dir);
}

// ── Making ──────────────────────────────────────────────────────────────────────────────────

// Makes the directory at the first `units` of `p`, where nothing is yet, under the ceiling of `mode`: 0, or the failure. Where
// that asks for rules of its own, the directory above is opened once, for its rules and to make it there.
static uint8_t kova_mkdir_one(const struct kova_path *p, size_t units, uint32_t mode, const char *at) {
    const enum kova_ceiling ceiling = kova_mode_ceiling(mode);
    struct kova_opening o = {.at = p->at, .units = units, .how = FILE_CREATE, .options = FILE_DIRECTORY_FILE, .links = KOVA_LINK_ITSELF};
    if (ceiling != KOVA_AS_FOLDER) {
        const size_t last = kova_path_last(p, units);
        const NTSTATUS s = kova_path_open(&o.in, p, kova_path_above(p, units), (struct kova_opening){.access = READ_CONTROL | FILE_TRAVERSE, .options = FILE_DIRECTORY_FILE});
        if (!NT_SUCCESS(s)) return kova_path_failure(s, p);
        o.at += last;
        o.units -= last;
    }
    struct kova_rules rules = {0};
    uint8_t failure = kova_rules_new(&rules, o.in, ceiling, true, NULL, at);
    if (failure == 0) {
        o.rules = rules.sd;
        HANDLE h;
        const NTSTATUS s = kova_nt_open(&h, NULL, o);
        if (NT_SUCCESS(s)) CloseHandle(h);
        else failure = kova_path_failure(s, p);
    }
    kova_rules_free(&rules);
    if (o.in != NULL) CloseHandle(o.in);
    return failure;
}

// Makes the directory at the first `units` of `p` and each missing one above it, each under the ceiling of `mode`: 0,
// or the failure; 7 where anything but a directory is at a part. One there already, through a link too, is success.
static uint8_t kova_mkdir_all(const struct kova_path *p, size_t units, uint32_t mode, const char *at) {
    for (bool again = false;; again = true) {
        HANDLE h;
        NTSTATUS s = kova_path_open(&h, p, units, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
        if (NT_SUCCESS(s)) CloseHandle(h);
        // Something else, or a link to nothing or to itself, is found as the directory is made.
        if (NT_SUCCESS(s) || units <= p->root) return NT_SUCCESS(s) ? 0 : kova_path_failure(s, p);
        const uint8_t failure = kova_mkdir_one(p, units, mode, at);
        if (failure == 0) return 0;
        if ((failure != 5 && failure != 9) || again) {
            // Another may have made it meanwhile.
            s = kova_path_open(&h, p, units, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
            if (NT_SUCCESS(s)) CloseHandle(h);
            return NT_SUCCESS(s) ? 0 : failure;
        }
        const uint8_t made = kova_mkdir_all(p, kova_path_above(p, units), mode, at);
        if (made != 0) return made;
    }
}

KOVA_RT uint8_t kova_native_os_mkdir(const kova_string *path, uint32_t mode, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    failure = p->literal ? 7 : kova_mkdir_all(p, p->units, mode, at);
    free(p);
    return failure;
}

// Of 36 letters and digits: names that differ by case alone are one here.
static void kova_random_letters(wchar_t *to, size_t n) {
    static const char letters[] = "abcdefghijklmnopqrstuvwxyz0123456789";
    for (size_t i = 0; i < n;) {
        uint8_t bits[32];
        (void)kova_sys_entropy(bits, sizeof bits);
        for (size_t k = 0; k < sizeof bits && i < n; k++)
            if (bits[k] < 252) to[i++] = (wchar_t)letters[bits[k] % 36];
    }
}

// Makes a new file or directory, by `o`, under the directory Windows gives for that, this user's alone from the start; so not
// on a disk that keeps no rules.
static uint8_t kova_temp_new(HANDLE *out, struct kova_opening o, const char *at) {
    wchar_t under[MAX_PATH + 2];
    const DWORD n = GetTempPath2W(sizeof under / sizeof *under, under);
    if (n == 0 || n >= sizeof under / sizeof *under) return n == 0 ? kova_os_failure((kova_sys_error)GetLastError()) : 4;
    kova_string dir = KOVA_STRING("", 0);
    kova_path_text(&dir, under, n, at);
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(dir, &failure, at);
    kova_drop_string(&dir);
    if (p == NULL) return failure;
    NTSTATUS s = kova_path_open(&o.in, p, p->units, (struct kova_opening){.access = FILE_TRAVERSE, .options = FILE_DIRECTORY_FILE});
    failure = NT_SUCCESS(s) ? 0 : kova_path_failure(s, p);
    free(p);
    if (failure != 0) return failure;
    struct kova_rules rules = {0};
    failure = kova_rules_new(&rules, o.in, KOVA_PRIVATE, (o.options & FILE_DIRECTORY_FILE) != 0, NULL, at);
    if (failure == 0) {
        wchar_t name[] = L"tmp.XXXXXX";
        o.at = name;
        o.units = 10;
        o.how = FILE_CREATE;
        o.links = KOVA_LINK_ITSELF;
        o.rules = rules.sd;
        int tries = 100;
        do {
            kova_random_letters(name + 4, 6);
            s = kova_nt_open(out, NULL, o);
        } while (s == KOVA_STATUS_NAME_COLLISION && --tries != 0);
        failure = NT_SUCCESS(s) ? 0 : kova_status_failure(s);
    }
    kova_rules_free(&rules);
    CloseHandle(o.in);
    return failure;
}

KOVA_RT uint8_t kova_os_mkdtemp(kova_string *out, const char *at) {
    HANDLE h;
    uint8_t failure = kova_temp_new(&h, (struct kova_opening){.options = FILE_DIRECTORY_FILE}, at);
    if (failure != 0) return failure;
    struct kova_path *const made = kova_final_path(h, &failure, at);
    CloseHandle(h);
    if (made != NULL) kova_path_text(out, made->at, made->units, at);
    free(made);
    return failure;
}

// ── Removing ────────────────────────────────────────────────────────────────────────────────

// Classes and flags that `winternl.h` doesn't name; the structures are Win32's.
#define KOVA_FILE_DISPOSITION_EX ((FILE_INFORMATION_CLASS)64)
#define KOVA_FILE_RENAME_EX ((FILE_INFORMATION_CLASS)65)
#define KOVA_REMOVE_READ_ONLY 0x10u
#define KOVA_REPLACE_READ_ONLY 0x40u

// Removes the name that `h` was opened by, to remove it. The name is free at once, though others have the file open,
// where the file system can do that; else once the last of them closes it.
static NTSTATUS kova_remove_open(HANDLE h) {
    IO_STATUS_BLOCK io;
    FILE_DISPOSITION_INFO_EX ask = {FILE_DISPOSITION_FLAG_DELETE | FILE_DISPOSITION_FLAG_POSIX_SEMANTICS | KOVA_REMOVE_READ_ONLY};
    NTSTATUS s = NtSetInformationFile(h, &io, &ask, sizeof ask, KOVA_FILE_DISPOSITION_EX);
    if (!kova_status_unknown(s)) return s;
    FILE_DISPOSITION_INFORMATION old = {TRUE};
    s = NtSetInformationFile(h, &io, &old, sizeof old, FileDispositionInformation);
    HANDLE again;
    if ((uint32_t)s != 0xc0000121 || kova_open_again(&again, h, FILE_WRITE_ATTRIBUTES) != 0) return s; // `STATUS_CANNOT_DELETE`: read-only
    (void)kova_set_basic(again, (FILE_BASIC_INFORMATION){.FileAttributes = FILE_ATTRIBUTE_NORMAL});
    CloseHandle(again);
    return NtSetInformationFile(h, &io, &old, sizeof old, FileDispositionInformation);
}

// 0, or the failure: 16 for a directory with names left in it.
static uint8_t kova_removed(HANDLE h) {
    const NTSTATUS s = kova_remove_open(h);
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

// Nothing there is success; so is a file where the path asks for a directory, as `os::stat` finds nothing there.
KOVA_RT uint8_t kova_native_os_remove(const kova_string *path, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure == 5 ? 0 : failure;
    HANDLE h;
    NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = DELETE, .links = KOVA_LINK_ITSELF});
    if (!NT_SUCCESS(s)) {
        failure = kova_status_failure(s);
        free(p);
        return failure == 5 ? 0 : failure;
    }
    struct kova_facts f = {.kind = 1};
    if (p->dir) failure = kova_facts(h, &f);
    if (failure == 0 && p->dir && f.kind != 2) {
        HANDLE to;
        s = kova_path_open(&to, p, p->units, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
        if (NT_SUCCESS(s)) CloseHandle(to);
        failure = NT_SUCCESS(s) ? 9 : 0;
    } else if (failure == 0) {
        failure = kova_removed(h);
    }
    CloseHandle(h);
    free(p);
    return failure;
}

// Removes what is at the name in the directory `in`, or at a path where that is NULL, and where it is a directory all it
// holds first: 0, or the first failure, after which the rest is still removed. Each thing is opened as itself, a link too,
// from the directory above, and looked at, listed and removed by that handle: whatever another process
// puts at a name meanwhile, nothing is reached through it.
static uint8_t kova_remove_at(HANDLE in, const wchar_t *at_name, size_t units, const char *at) {
    HANDLE h;
    const NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){.in = in, .at = at_name, .units = units, .access = DELETE, .links = KOVA_LINK_ITSELF});
    if (!NT_SUCCESS(s)) {
        const uint8_t failure = kova_status_failure(s);
        return failure == 5 ? 0 : failure;
    }
    uint8_t first = 0, failure = kova_removed(h);
    struct kova_facts f;
    if (failure != 0 && kova_facts(h, &f) == 0 && f.kind == 2) {
        HANDLE list;
        struct kova_dir_name *names;
        size_t count;
        first = kova_open_again(&list, h, FILE_LIST_DIRECTORY | FILE_TRAVERSE);
        if (first == 0) {
            first = kova_dir_names(list, &names, &count, at);
            if (first == 0) {
                for (size_t i = 0; i < count; i++) {
                    struct kova_path *const name = kova_entry_new(names[i].name, at);
                    const uint8_t r = name == NULL ? 4 : kova_remove_at(list, name->at, name->units, at);
                    free(name);
                    if (first == 0) first = r;
                }
                kova_dir_names_free(names, count);
            }
            CloseHandle(list);
        }
        failure = kova_removed(h);
    }
    CloseHandle(h);
    return failure == 0 ? 0 : first != 0 ? first : failure;
}

KOVA_RT uint8_t kova_native_os_remove_tree(const kova_string *path, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure == 5 ? 0 : failure;
    failure = kova_remove_at(NULL, p->at, p->units, at);
    free(p);
    return failure;
}

KOVA_RT uint8_t kova_native_os_edit_entry(int32_t parent, const kova_string *name, uint8_t how, const char *at) {
    struct kova_path *const p = how > 2 ? NULL : kova_entry_new(*name, at);
    if (p == NULL) return 4;
    const HANDLE in = kova_handle(parent);
    HANDLE h;
    uint8_t failure;
    if (p->units == 0) { // `.`, as Linux answers for it
        failure = how == 0 ? 7 : how == 1 ? 8 : 4;
    } else if (how == 0) {
        const NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){
            .in = in, .at = p->at, .units = p->units, .how = FILE_CREATE, .options = FILE_DIRECTORY_FILE, .links = KOVA_LINK_ITSELF});
        failure = NT_SUCCESS(s) ? 0 : kova_status_failure(s);
        if (NT_SUCCESS(s)) CloseHandle(h);
    } else {
        const NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){.in = in, .at = p->at, .units = p->units, .access = DELETE, .links = KOVA_LINK_ITSELF});
        failure = NT_SUCCESS(s) ? 0 : kova_status_failure(s);
        if (NT_SUCCESS(s)) {
            struct kova_facts f;
            failure = kova_facts(h, &f);
            if (failure == 0) failure = how == 1 && f.kind == 2 ? 8 : how == 2 && f.kind != 2 ? 9 : kova_removed(h);
            CloseHandle(h);
        }
    }
    free(p);
    return failure;
}

KOVA_SYS void kova_real_unlink(int32_t dir, kova_string name, const char *at) {
    (void)kova_native_os_edit_entry(dir, &name, 1, at);
}

// ── Names moved and added ───────────────────────────────────────────────────────────────────

enum kova_publish_mode { KOVA_LINK_ENTRY, KOVA_MOVE_NOREPLACE, KOVA_MOVE_REPLACE };

// Gives the open file `h` the name in the directory `to_dir`, or the path where that is NULL, in place of its own or
// beside it. One that is there already is replaced at once, though others have it open and it is read-only; where the
// file system can't do that, only one that nobody has open.
static NTSTATUS kova_publish_open(HANDLE h, HANDLE to_dir, const wchar_t *to, size_t units, enum kova_publish_mode mode, const char *at) {
    _Static_assert(offsetof(FILE_RENAME_INFO, FileName) == offsetof(FILE_LINK_INFORMATION, FileName) &&
                   offsetof(FILE_RENAME_INFO, RootDirectory) == offsetof(FILE_LINK_INFORMATION, RootDirectory), "one record for both");
    const size_t size = sizeof(FILE_RENAME_INFO) + units * sizeof *to;
    FILE_RENAME_INFO *const ask = kova_alloc(size, at);
    memset(ask, 0, sizeof *ask);
    ask->RootDirectory = to_dir;
    ask->FileNameLength = (DWORD)(units * sizeof *to);
    memcpy(ask->FileName, to, units * sizeof *to);
    IO_STATUS_BLOCK io;
    NTSTATUS s;
    if (mode == KOVA_LINK_ENTRY) {
        s = NtSetInformationFile(h, &io, ask, (ULONG)size, FileLinkInformation);
    } else {
        const bool replace = mode == KOVA_MOVE_REPLACE;
        ask->Flags = FILE_RENAME_FLAG_POSIX_SEMANTICS | (replace ? FILE_RENAME_FLAG_REPLACE_IF_EXISTS | KOVA_REPLACE_READ_ONLY : 0u);
        s = NtSetInformationFile(h, &io, ask, (ULONG)size, KOVA_FILE_RENAME_EX);
        if (kova_status_unknown(s)) {
            ask->Flags = 0;
            ask->ReplaceIfExists = replace;
            s = NtSetInformationFile(h, &io, ask, (ULONG)size, FileRenameInformation);
        }
    }
    free(ask);
    return s;
}

// The failure of such a move. A file over a directory, which is 8, reads as a permission refused.
static uint8_t kova_publish_failure(NTSTATUS s, HANDLE h, HANDLE to_dir, const wchar_t *to, size_t units) {
    if (s == KOVA_STATUS_ACCESS_DENIED) {
        HANDLE there;
        struct kova_facts from, over;
        const NTSTATUS found = kova_nt_open(&there, NULL, (struct kova_opening){.in = to_dir, .at = to, .units = units, .links = KOVA_LINK_ITSELF});
        const bool known = NT_SUCCESS(found) && kova_facts(there, &over) == 0 && kova_facts(h, &from) == 0;
        if (NT_SUCCESS(found)) CloseHandle(there);
        if (known && over.kind == 2 && from.kind != 2) return 8;
    }
    return kova_status_failure(s);
}

static uint8_t kova_publish_entry(int32_t from_dir, const kova_string *from, int32_t to_dir, const kova_string *to, enum kova_publish_mode mode, const char *at) {
    struct kova_path *const source = kova_entry_new(*from, at), *const target = kova_entry_new(*to, at);
    uint8_t failure = 4;
    if (source != NULL && target != NULL && source->units != 0 && target->units != 0) {
        HANDLE h;
        NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){
            .in = kova_handle(from_dir), .at = source->at, .units = source->units, .links = KOVA_LINK_ITSELF,
            .access = mode == KOVA_LINK_ENTRY ? FILE_WRITE_ATTRIBUTES : DELETE});
        failure = NT_SUCCESS(s) ? 0 : kova_status_failure(s);
        if (NT_SUCCESS(s)) {
            // Another name of the same file there is one too, though NTFS then only drops the first and says it is done.
            HANDLE there = NULL;
            const bool taken = mode == KOVA_MOVE_NOREPLACE && NT_SUCCESS(kova_nt_open(&there, NULL, (struct kova_opening){
                .in = kova_handle(to_dir), .at = target->at, .units = target->units, .links = KOVA_LINK_ITSELF}));
            if (taken) CloseHandle(there);
            s = taken ? KOVA_STATUS_NAME_COLLISION : kova_publish_open(h, kova_handle(to_dir), target->at, target->units, mode, at);
            if (s == KOVA_STATUS_NOT_SAME_DEVICE) failure = KOVA_CROSS_DEVICE;
            else if (s == KOVA_STATUS_FILE_IS_A_DIRECTORY && mode == KOVA_LINK_ENTRY) failure = 6; // no second name for a directory, as elsewhere
            else if (!NT_SUCCESS(s)) failure = kova_publish_failure(s, h, kova_handle(to_dir), target->at, target->units);
            CloseHandle(h);
        }
    }
    free(source);
    free(target);
    return failure;
}

KOVA_RT uint8_t kova_native_os_link_entry(int32_t from_dir, const kova_string *from, int32_t to_dir, const kova_string *to, const char *at) {
    return kova_publish_entry(from_dir, from, to_dir, to, KOVA_LINK_ENTRY, at);
}

KOVA_RT uint8_t kova_native_os_move_entry(int32_t from_dir, const kova_string *from, int32_t to_dir, const kova_string *to, bool replace, const char *at) {
    if (replace) return kova_publish_entry(from_dir, from, to_dir, to, KOVA_MOVE_REPLACE, at);
    // A name that differs from the old one by case alone would be no collision.
    struct kova_identity a, b;
    uint8_t failure = kova_identity(kova_handle(from_dir), &a);
    if (failure == 0) failure = kova_identity(kova_handle(to_dir), &b);
    if (failure != 0) return failure;
    if (kova_identity_same(&a, &b)) return KOVA_SAME_DIRECTORY;
    return kova_publish_entry(from_dir, from, to_dir, to, KOVA_MOVE_NOREPLACE, at);
}

KOVA_RT uint8_t kova_native_os_rename(const kova_string *from, const kova_string *to, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const a = kova_path_new(*from, &failure, at);
    struct kova_path *const b = a == NULL ? NULL : kova_path_new(*to, &failure, at);
    if (a != NULL && b != NULL) {
        HANDLE h;
        NTSTATUS s = kova_path_open(&h, a, a->units, (struct kova_opening){.access = DELETE, .links = KOVA_LINK_ITSELF});
        failure = NT_SUCCESS(s) ? 0 : kova_path_failure(s, a);
        if (NT_SUCCESS(s)) {
            struct kova_facts f;
            failure = kova_facts(h, &f);
            if (failure == 0 && f.kind != 2 && (a->dir || b->dir)) failure = 9;
            if (failure == 0 && f.kind == 2) { // onto a link to a directory, which Windows would replace
                HANDLE there;
                struct kova_facts over = {0};
                s = kova_path_open(&there, b, b->units, (struct kova_opening){.links = KOVA_LINK_ITSELF});
                if (NT_SUCCESS(s)) {
                    if (kova_facts(there, &over) == 0 && over.kind == 3) failure = 9;
                    CloseHandle(there);
                }
            }
            // Into itself, which Windows refuses as it does a directory in use.
            if (failure == 0 && f.kind == 2 && b->units > a->units && b->at[a->units] == '\\' && _wcsnicmp(a->at, b->at, a->units) == 0) failure = 4;
            if (failure == 0) {
                s = kova_publish_open(h, NULL, b->at, b->units, KOVA_MOVE_REPLACE, at);
                if (s == KOVA_STATUS_PATH_NOT_FOUND) failure = kova_path_failure(s, b);
                else if (!NT_SUCCESS(s)) failure = kova_publish_failure(s, h, NULL, b->at, b->units);
            }
            CloseHandle(h);
        }
    }
    free(a);
    free(b);
    return failure;
}

// ── Links ───────────────────────────────────────────────────────────────────────────────────

static uint8_t kova_readlink_path(const struct kova_path *p, kova_string *out, const char *at) {
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.links = p->dir ? KOVA_LINKS_FOLLOWED : KOVA_LINK_ITSELF});
    if (!NT_SUCCESS(s)) return kova_status_failure(s);
    const uint8_t failure = kova_link_target(h, out, at);
    CloseHandle(h);
    return failure;
}

KOVA_RT uint8_t kova_native_os_readlink(const kova_string *path, kova_string *out, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    failure = kova_readlink_path(p, out, at);
    free(p);
    return failure;
}

// Windows follows no `/` in a target, so it holds `\`, which `os::readlink` turns back. A link is made for a file or for
// a directory: what its target is now, a file where nothing is there. Only a user with the right to may make one, or
// anyone where the machine is set up for developers.
KOVA_RT uint8_t kova_native_os_symlink(const kova_string *target, const kova_string *path, const char *at) {
    if (target->len == 0) return 5;
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    if (p->dir || p->literal) {
        HANDLE h;
        const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.links = KOVA_LINK_ITSELF});
        failure = NT_SUCCESS(s) ? 7 : kova_path_failure(s, p);
        if (NT_SUCCESS(s)) CloseHandle(h);
        free(p);
        return failure;
    }
    wchar_t *const text = kova_alloc((target->len + 1) * sizeof *text, at);
    const size_t n = target->len > KOVA_PATH_MAX ? SIZE_MAX : kova_wide_units(target->ptr, target->len, text, target->len + 1);
    failure = n == SIZE_MAX ? 4 : 0;
    if (failure == 0) {
        for (size_t i = 0; i < n; i++)
            if (text[i] == '/') text[i] = '\\';
        // From the folder on the path and from its place on the disk, as `kova_path_follow` says.
        uint8_t unused;
        HANDLE h;
        const size_t above = kova_path_above(p, p->units);
        struct kova_path *disk = NULL;
        if (NT_SUCCESS(kova_path_open(&h, p, above, (struct kova_opening){.options = FILE_DIRECTORY_FILE}))) {
            disk = kova_final_path(h, &unused, at);
            CloseHandle(h);
        }
        bool dir = false;
        for (int i = 0; i < 2 && disk != NULL && !dir; i++) {
            struct kova_path *const leads = i == 0 ? kova_path_job(0, *target, p, above, &unused, at) : kova_path_job(0, *target, disk, disk->units, &unused, at);
            dir = leads != NULL && NT_SUCCESS(kova_path_open(&h, leads, leads->units, (struct kova_opening){.options = FILE_DIRECTORY_FILE}));
            if (dir) CloseHandle(h);
            free(leads);
        }
        free(disk);
        p->at[1] = '\\'; // Win32's name
        if (!CreateSymbolicLinkW(p->at, text, SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE | (dir ? SYMBOLIC_LINK_FLAG_DIRECTORY : 0u)))
            failure = kova_os_failure((kova_sys_error)GetLastError());
        p->at[1] = '?';
    }
    if (failure == 6 || failure == 7) { // one there already to the same is success, and what else is there may read as a refusal
        HANDLE there;
        if (NT_SUCCESS(kova_path_open(&there, p, p->units, (struct kova_opening){.links = KOVA_LINK_ITSELF}))) {
            CloseHandle(there);
            failure = 7;
        }
        kova_string held = KOVA_STRING("", 0), asked = KOVA_STRING("", 0);
        if (kova_readlink_path(p, &held, at) == 0) {
            kova_path_text(&asked, text, n, at);
            if (kova_cmp_string(held, asked) == 0) failure = 0;
        }
        kova_drop_string(&held);
        kova_drop_string(&asked);
    }
    free(text);
    free(p);
    return failure;
}

KOVA_RT uint8_t kova_native_os_same_file(const kova_string *a, const kova_string *b, bool *same, const char *at) {
    struct kova_identity id[2];
    const kova_string *const paths[2] = {a, b};
    *same = false;
    for (int i = 0; i < 2; i++) {
        uint8_t failure = 0;
        struct kova_path *const p = kova_path_new(*paths[i], &failure, at);
        if (p == NULL) return failure == 5 ? 0 : failure;
        HANDLE h;
        const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.options = p->dir ? FILE_DIRECTORY_FILE : 0});
        free(p);
        failure = NT_SUCCESS(s) ? kova_identity(h, &id[i]) : kova_status_failure(s);
        if (NT_SUCCESS(s)) CloseHandle(h);
        if (failure != 0) return s == KOVA_STATUS_NOT_A_DIRECTORY || failure == 5 ? 0 : failure;
    }
    *same = kova_identity_same(&id[0], &id[1]);
    return 0;
}

// ── Modes and times ─────────────────────────────────────────────────────────────────────────

// Hands the rules of the directory `h` on to what is in it, as Windows' own tools do: a name in it may be opened by its path
// though the directory itself lets nobody in. What has a list of its own keeps that, unless `closed`: then nobody but who may
// open the directory may open anything in it. 0, or the first failure, after which the rest still gets them.
static uint8_t kova_rules_spread(HANDLE h, bool closed, const char *at) {
    HANDLE in, one;
    struct kova_dir_name *names = NULL;
    size_t count = 0;
    uint8_t first = kova_open_again(&in, h, FILE_LIST_DIRECTORY | FILE_TRAVERSE | READ_CONTROL);
    if (first != 0) return first;
    const PSECURITY_DESCRIPTOR above = kova_rules_of(in, at);
    first = above == NULL ? kova_os_failure((kova_sys_error)GetLastError()) : kova_dir_names(in, &names, &count, at);
    for (size_t i = 0; i < count; i++) {
        struct kova_path *const name = kova_entry_new(names[i].name, at);
        const NTSTATUS s = name == NULL ? KOVA_STATUS_ACCESS_DENIED : kova_nt_open(&one, NULL, (struct kova_opening){
            .in = in, .at = name->at, .units = name->units, .access = READ_CONTROL | WRITE_DAC, .links = KOVA_LINK_ITSELF});
        free(name);
        uint8_t failure = NT_SUCCESS(s) ? 0 : kova_status_failure(s);
        if (NT_SUCCESS(s)) {
            struct kova_rules rules = {0};
            struct kova_facts f;
            const PSECURITY_DESCRIPTOR held = kova_rules_of(one, at);
            SECURITY_DESCRIPTOR owner;
            SECURITY_DESCRIPTOR_CONTROL how = 0;
            DWORD revision;
            failure = held == NULL || !GetSecurityDescriptorControl(held, &how, &revision) ? kova_os_failure((kova_sys_error)GetLastError()) : kova_facts(one, &f);
            if (failure == 0 && (closed || !(how & SE_DACL_PROTECTED))) {
                const bool ok = InitializeSecurityDescriptor(&owner, SECURITY_DESCRIPTOR_REVISION) && SetSecurityDescriptorOwner(&owner, kova_rules_user(&rules.user, held), FALSE) &&
                                kova_rules_inherit(&rules, above, closed ? &owner : held, f.kind == 2);
                failure = ok ? kova_rules_set(one, rules.folder) : kova_os_failure((kova_sys_error)GetLastError());
                const uint8_t under = f.kind == 2 ? kova_rules_spread(one, closed, at) : 0;
                if (failure == 0) failure = under;
            }
            kova_rules_free(&rules);
            free(held);
            CloseHandle(one);
        }
        if (first == 0 && failure != 5) first = failure;
    }
    kova_dir_names_free(names, count);
    free(above);
    CloseHandle(in);
    return first;
}

// Gives the file or directory `h` the rules that `mode` would have made it with (`os/windows/access.h`). One that asks for
// its folder's leaves a list that follows the folder's as it is, whatever was added to it.
static uint8_t kova_chmod_rules(HANDLE h, uint32_t mode, bool dir, const char *at) {
    const enum kova_ceiling ceiling = kova_mode_ceiling(mode);
    HANDLE own, in = h; // for a private one, on the same disk
    uint8_t failure = kova_open_again(&own, h, READ_CONTROL);
    if (failure != 0) return failure;
    const PSECURITY_DESCRIPTOR now = kova_rules_of(own, at);
    SECURITY_DESCRIPTOR_CONTROL how = 0;
    DWORD revision;
    if (now == NULL || !GetSecurityDescriptorControl(now, &how, &revision)) failure = kova_os_failure((kova_sys_error)GetLastError());
    CloseHandle(own);
    if (failure != 0 || (ceiling == KOVA_AS_FOLDER && !(how & SE_DACL_PROTECTED))) {
        free(now);
        return failure;
    }
    if (ceiling != KOVA_PRIVATE) {
        struct kova_path *const p = kova_final_path(h, &failure, at);
        if (p != NULL) {
            const NTSTATUS s = kova_path_open(&in, p, kova_path_above(p, p->units), (struct kova_opening){.access = READ_CONTROL, .options = FILE_DIRECTORY_FILE});
            if (!NT_SUCCESS(s)) failure = kova_status_failure(s);
        }
        free(p);
    }
    struct kova_rules rules = {0};
    if (failure == 0) failure = kova_rules_new(&rules, in, ceiling, dir, now, at);
    if (failure == 0) failure = kova_open_again(&own, h, WRITE_DAC);
    if (failure == 0) {
        failure = kova_rules_set(own, rules.sd);
        CloseHandle(own);
    }
    kova_rules_free(&rules);
    free(now);
    if (in != h && in != NULL) CloseHandle(in);
    if (failure != 0 || !dir) return failure;
    // Something another user made in it may refuse. That is a failure only where the mode was to keep others out.
    failure = kova_rules_spread(h, ceiling == KOVA_PRIVATE, at);
    return ceiling == KOVA_AS_FOLDER ? 0 : failure;
}

KOVA_RT uint8_t kova_native_os_chmod(const kova_string *path, uint32_t mode, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_WRITE_ATTRIBUTES, .options = p->dir ? FILE_DIRECTORY_FILE : 0});
    failure = NT_SUCCESS(s) ? 0 : kova_path_failure(s, p);
    free(p);
    if (failure != 0) return failure;
    struct kova_facts f;
    failure = kova_facts(h, &f);
    if (failure == 0 && kova_keeps_rules(h)) failure = kova_chmod_rules(h, mode, f.kind == 2, at);
    else if (failure == 0 && kova_mode_ceiling(mode) == KOVA_PRIVATE) failure = 4; // as where it would be made so
    if (failure == 0 && f.kind == 1) {
        const DWORD kept = f.all.FileAttributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_ARCHIVE |
                                                   FILE_ATTRIBUTE_TEMPORARY | FILE_ATTRIBUTE_OFFLINE | FILE_ATTRIBUTE_NOT_CONTENT_INDEXED);
        const DWORD now = mode & 0222 ? kept : kept | FILE_ATTRIBUTE_READONLY;
        failure = kova_set_basic(h, (FILE_BASIC_INFORMATION){.FileAttributes = now == 0 ? FILE_ATTRIBUTE_NORMAL : now});
    }
    CloseHandle(h);
    return failure;
}

KOVA_RT uint8_t kova_native_os_set_mtime(const kova_string *path, int64_t seconds, uint32_t nanos, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_WRITE_ATTRIBUTES, .options = p->dir ? FILE_DIRECTORY_FILE : 0});
    failure = NT_SUCCESS(s) ? kova_set_basic(h, (FILE_BASIC_INFORMATION){.LastWriteTime = kova_time_to(seconds, nanos)}) : kova_path_failure(s, p);
    if (NT_SUCCESS(s)) CloseHandle(h);
    free(p);
    return failure;
}

// ── On the disk for good ────────────────────────────────────────────────────────────────────

// Of a directory too: NTFS then writes out its journal. No text of Microsoft's says that a rename is kept from then on
// through a loss of power.
KOVA_RT uint8_t kova_os_sync(int32_t fd, const char *at) {
    (void)at;
    const HANDLE h = kova_file_handle(fd);
    // A pipe would wait for its reader.
    if (fd < 3 && GetFileType(h) == FILE_TYPE_PIPE) return 4;
    return FlushFileBuffers(h) ? 0 : kova_os_failure((kova_sys_error)GetLastError());
}

// Windows syncs only what is open to change.
KOVA_RT uint8_t kova_native_os_sync_dir(const kova_string *path, const char *at) {
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(*path, &failure, at);
    if (p == NULL) return failure;
    HANDLE h;
    const NTSTATUS s = kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_ADD_FILE, .options = FILE_DIRECTORY_FILE});
    failure = NT_SUCCESS(s) ? kova_os_sync((int32_t)(intptr_t)h, at) : kova_path_failure(s, p);
    if (NT_SUCCESS(s)) CloseHandle(h);
    free(p);
    return failure;
}

// `fs::Draft`: a hidden file beside the one it replaces, renamed over it at the end. Windows itself removes it if the
// program ends before, where the file system can take that back at the end; elsewhere a crash leaves it. Until the end
// only this user can open it, where the file system keeps rules.
static bool kova_draft_on_close(HANDLE h) {
    return kova_volume_flags(h) & FILE_SUPPORTS_POSIX_UNLINK_RENAME;
}

KOVA_RT int32_t kova_native_os_draft_open(const kova_string *path, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, kova_string *temp, const char *at) {
    (void)mode; // `finish`'s
    uint8_t failure = 0;
    struct kova_path *p = kova_path_new(*path, &failure, at);
    if (p == NULL) return -(int32_t)failure;
    // Only an ordinary draft follows a link at the last name.
    for (unsigned hops = 0; !private_file && failure == 0; hops++) {
        struct kova_path *const to = kova_path_follow(p, &failure, at);
        if (to == NULL) break;
        free(p);
        p = to;
        if (hops == KOVA_LINK_HOPS) failure = 4;
    }
    if (failure == 0 && (p->dir || p->literal)) failure = p->literal ? 4 : kova_named_dir(p, false);
    if (failure == 0) {
        HANDLE there;
        struct kova_facts f = {.kind = 1};
        const NTSTATUS s = kova_path_open(&there, p, p->units, (struct kova_opening){.links = KOVA_LINK_ITSELF});
        if (NT_SUCCESS(s)) {
            failure = kova_facts(there, &f);
            CloseHandle(there);
        } else if (s != KOVA_STATUS_NAME_NOT_FOUND) {
            failure = kova_path_failure(s, p);
        }
        if (failure == 0 && (f.kind == 2 || f.kind == 4)) failure = f.kind == 2 ? 8 : 4;
    }
    HANDLE in = NULL, h = NULL;
    if (failure == 0) {
        const NTSTATUS s = kova_path_open(&in, p, kova_path_above(p, p->units), (struct kova_opening){
            .access = FILE_ADD_FILE | FILE_TRAVERSE | READ_CONTROL, .options = FILE_DIRECTORY_FILE});
        if (!NT_SUCCESS(s)) failure = kova_path_failure(s, p);
    }
    struct kova_rules rules = {0};
    const bool rules_kept = failure == 0 && kova_keeps_rules(in);
    if (failure == 0 && (private_file || rules_kept)) failure = kova_rules_new(&rules, in, KOVA_PRIVATE, false, NULL, at);
    const size_t last = kova_path_last(p, p->units);
    // `.<name>.<random>.draft`, the name cut so that the whole stays under Windows' 255.
    wchar_t hidden[256] = L".";
    const size_t cut = p->units - last < 200 ? p->units - last : 200;
    const size_t units = 1 + cut + 1 + 20 + 6;
    if (failure == 0) {
        memcpy(hidden + 1, p->at + last, cut * sizeof *hidden);
        hidden[1 + cut] = '.';
        memcpy(hidden + 1 + cut + 1 + 20, L".draft", 6 * sizeof *hidden);
        NTSTATUS s;
        int tries = 100;
        do {
            kova_random_letters(hidden + 1 + cut + 1, 20);
            s = kova_nt_open(&h, NULL, (struct kova_opening){
                .in = in, .at = hidden, .units = units, .how = FILE_CREATE, .links = KOVA_LINK_ITSELF, .overlapped = true, .rules = rules.sd,
                .access = FILE_WRITE_DATA | FILE_WRITE_ATTRIBUTES | DELETE | READ_CONTROL | WRITE_DAC, .attributes = FILE_ATTRIBUTE_HIDDEN,
                .options = FILE_NON_DIRECTORY_FILE | (kova_draft_on_close(in) ? FILE_DELETE_ON_CLOSE : 0u)});
        } while (s == KOVA_STATUS_NAME_COLLISION && --tries != 0);
        if (!NT_SUCCESS(s)) failure = kova_status_failure(s);
    }
    kova_rules_free(&rules);
    if (failure != 0) {
        if (in != NULL) CloseHandle(in);
        free(p);
        return -(int32_t)failure;
    }
    *dir = (int32_t)(intptr_t)in;
    kova_path_text(name, p->at + last, p->units - last, at);
    kova_path_text(temp, hidden, units, at);
    free(p);
    return kova_file_new(h);
}

// The rules and attributes of the file that the draft replaces, or of a new one. A private draft keeps its own.
static uint8_t kova_draft_dress(HANDLE h, HANDLE in, const struct kova_path *name, bool private_file, uint32_t mode, const char *at) {
    HANDLE old = NULL;
    struct kova_facts f = {0};
    const bool rules_kept = !private_file && kova_keeps_rules(in);
    const NTSTATUS s = kova_nt_open(&old, NULL, (struct kova_opening){
        .in = in, .at = name->at, .units = name->units, .links = KOVA_LINK_ITSELF, .access = rules_kept ? READ_CONTROL : 0});
    uint8_t failure = NT_SUCCESS(s) ? kova_facts(old, &f) : s == KOVA_STATUS_NAME_NOT_FOUND ? 0 : kova_status_failure(s);
    if (failure == 0 && f.kind == 2) failure = 8;
    const bool replaces = failure == 0 && f.kind == 1;
    if (failure == 0 && !private_file) {
        struct kova_rules rules = {0};
        const PSECURITY_DESCRIPTOR held = rules_kept ? kova_rules_of(replaces ? old : h, at) : NULL;
        if (rules_kept && held == NULL) failure = kova_os_failure((kova_sys_error)GetLastError());
        else if (replaces) rules.sd = held;
        else failure = kova_rules_new(&rules, in, kova_mode_ceiling(mode), false, held, at);
        if (failure == 0 && rules.sd != NULL) failure = kova_rules_set(h, rules.sd);
        kova_rules_free(&rules);
        free(held);
    }
    if (old != NULL) CloseHandle(old);
    if (failure != 0) return failure;
    const DWORD kept = replaces ? f.all.FileAttributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM | (private_file ? 0u : FILE_ATTRIBUTE_READONLY)) :
                       private_file ? 0 : kova_mode_attributes(mode) & FILE_ATTRIBUTE_READONLY;
    return kova_set_basic(h, (FILE_BASIC_INFORMATION){.FileAttributes = kept | FILE_ATTRIBUTE_ARCHIVE});
}

KOVA_RT uint8_t kova_native_os_draft_finish(int32_t fd, int32_t dir, const kova_string *name, bool private_file, uint32_t mode, kova_string *temp, const char *at) {
    const HANDLE h = kova_handle(fd), in = kova_handle(dir);
    struct kova_path *const target = kova_entry_new(*name, at);
    if (target == NULL) return 4;
    uint8_t failure = kova_draft_dress(h, in, target, private_file, mode, at);
    if (failure == 0) failure = kova_os_sync(fd, at);
    if (failure == 0 && kova_draft_on_close(in)) {
        FILE_DISPOSITION_INFO_EX keep = {FILE_DISPOSITION_FLAG_ON_CLOSE};
        IO_STATUS_BLOCK io;
        const NTSTATUS s = NtSetInformationFile(h, &io, &keep, sizeof keep, KOVA_FILE_DISPOSITION_EX);
        if (!NT_SUCCESS(s)) failure = kova_status_failure(s);
    }
    if (failure == 0) {
        const NTSTATUS s = kova_publish_open(h, in, target->at, target->units, KOVA_MOVE_REPLACE, at);
        if (!NT_SUCCESS(s)) failure = kova_publish_failure(s, h, in, target->at, target->units);
    }
    free(target);
    if (failure != 0) return failure; // the hidden file goes as the draft is dropped
    kova_drop_string(temp);
    *temp = KOVA_STRING("", 0);
    return kova_os_sync(dir, at);
}
