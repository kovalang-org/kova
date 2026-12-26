// What can be asked of an open handle, and done with it: calls that know nothing of tasks, stops or the runtime's
// own files, which the compiler's process uses too (src/host/os/windows/).

// The open file `h` again, for more than it was opened for; not one whose last name is gone.
static uint8_t kova_open_again(HANDLE *out, HANDLE h, ACCESS_MASK access) {
    const NTSTATUS s = kova_nt_open(out, NULL, (struct kova_opening){.in = h, .at = L"", .access = access, .links = KOVA_LINK_ITSELF});
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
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

static NTSTATUS kova_set_size(HANDLE h, uint64_t size) {
    FILE_END_OF_FILE_INFORMATION end = {.EndOfFile.QuadPart = (int64_t)size};
    IO_STATUS_BLOCK io;
    return NtSetInformationFile(h, &io, &end, sizeof end, FileEndOfFileInformation);
}

// Sets what isn't 0 of a file's times and attributes.
static uint8_t kova_set_basic(HANDLE h, FILE_BASIC_INFORMATION facts) {
    IO_STATUS_BLOCK io;
    const NTSTATUS s = NtSetInformationFile(h, &io, &facts, sizeof facts, FileBasicInformation);
    return NT_SUCCESS(s) ? 0 : kova_status_failure(s);
}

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
