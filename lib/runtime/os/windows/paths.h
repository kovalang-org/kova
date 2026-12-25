// A path of Kova's as Windows is given it, and the one call that opens what it names.
//
// Windows' own names are taken: `\??\C:\a\b`, which Win32 spells `\\?\C:\a\b`. So a path may be 32,766 units long, and
// a name means itself: `end.` keeps its dot, and `nul` is a file, the device being `//./NUL`. `/` and `\` both separate
// names. `.` and `..` go as text, before Windows sees the path. What Windows would read as something else than a name is
// refused: `C:x`, which hangs on a drive's own directory, and a `:` in a name, which names a part of a file.

struct kova_path {
    size_t units, root; // how long it is, and what comes before its first name, with a `\` at the end
    bool dir; // spelled as only a directory is: a separator at the end, a last `.` or `..`, or no name at all
    bool literal; // a name of Windows' own, as `//./NUL` or `//./pipe/x`, handed on as it is
    wchar_t at[]; // a NUL after it
};

// The most `UNICODE_STRING` counts.
#define KOVA_PATH_MAX ((size_t)32766)

static void kova_path_put(struct kova_path *to, const wchar_t *from, size_t n) {
    memcpy(to->at + to->units, from, n * sizeof *from);
    to->units += n;
}

static size_t kova_name_units(const wchar_t *p) {
    size_t n = 0;
    while (p[n] != 0 && p[n] != '\\') n++;
    return n;
}

static bool kova_name_dots(const wchar_t *p, size_t n) {
    return p[0] == '.' && (n == 1 || (n == 2 && p[1] == '.'));
}

static bool kova_wide_drive(const wchar_t *p) {
    return (p[0] | 32) >= 'a' && (p[0] | 32) <= 'z' && p[1] == ':';
}

// Writes the root that an absolute path starts with, its `/` made `\` before, and gives what follows it. NULL: the path
// hangs on the current directory, or, with a `\` in front, on its root.
static const wchar_t *kova_path_root(struct kova_path *to, const wchar_t *p) {
    bool share = false;
    if (p[0] == '\\' && p[1] == '\\' && (p[2] == '?' || p[2] == '.') && p[3] == '\\') {
        share = _wcsnicmp(p + 4, L"UNC\\", 4) == 0;
        if (share) p += 8;
        else if (kova_wide_drive(p + 4) && p[6] == '\\') p += 4;
        else {
            to->literal = true;
            kova_path_put(to, L"\\??\\", 4);
            kova_path_put(to, p + 4, wcslen(p + 4));
            return p + wcslen(p);
        }
    } else if (p[0] == '\\' && p[1] == '\\') {
        share = true;
        p += 2;
    }
    if (share) {
        const wchar_t *const server = p;
        const size_t n = kova_name_units(server);
        p += n;
        while (*p == '\\') p++;
        const size_t m = kova_name_units(p);
        // `//x`, which `"${dir}/x"` makes of the root: no share without its server.
        if (n == 0 || m == 0 || kova_name_dots(server, n) || kova_name_dots(p, m)) return NULL;
        kova_path_put(to, L"\\??\\UNC\\", 8);
        kova_path_put(to, server, n);
        kova_path_put(to, L"\\", 1);
        kova_path_put(to, p, m);
        p += m;
    } else if (kova_wide_drive(p) && p[2] == '\\') {
        const wchar_t drive[] = {(wchar_t)(p[0] & ~32), ':'};
        kova_path_put(to, L"\\??\\", 4);
        kova_path_put(to, drive, 2);
        p += 2;
    } else {
        return NULL;
    }
    kova_path_put(to, L"\\", 1);
    to->root = to->units;
    return p;
}

// Adds the names in `p` to the directory `to`, each with a `\` after it. False for one that Windows would read as
// something else.
static bool kova_path_names(struct kova_path *to, const wchar_t *p) {
    for (;;) {
        to->dir = true;
        while (*p == '\\') p++;
        const size_t n = kova_name_units(p);
        if (n == 0) return true;
        if (kova_name_dots(p, n)) {
            if (n == 2 && to->units > to->root)
                do to->units--; while (to->units > to->root && to->at[to->units - 1] != '\\');
        } else {
            for (size_t i = 0; i < n; i++)
                if (p[i] == ':') return false;
            kova_path_put(to, p, n);
            kova_path_put(to, L"\\", 1);
            to->dir = false;
        }
        p += n;
        if (*p == 0) return true;
    }
}

// The current directory, by `free`: never NULL.
static wchar_t *kova_wide_cwd(const char *at) {
    for (DWORD room = MAX_PATH;;) {
        wchar_t *const cwd = kova_alloc(room * sizeof *cwd, at);
        const DWORD n = GetCurrentDirectoryW(room, cwd);
        if (n < room) {
            cwd[n] = 0;
            return cwd;
        }
        free(cwd);
        room = n;
    }
}

// `path`, in one block after `size` bytes of the caller's, so that a job owns both. It hangs on the first `under` units of
// `base`, a directory, or on the current one where that is NULL. `*failure` is 0, or for a NULL 5 for an empty path, and 4
// for one that names nothing on Windows, that isn't WTF-8 or that is too long.
static void *kova_path_job(size_t size, kova_string path, const struct kova_path *base, size_t under, uint8_t *failure, const char *at) {
    *failure = path.len == 0 ? 5 : 4;
    if (path.len == 0 || path.len > 4 * KOVA_PATH_MAX) return NULL;
    wchar_t *const text = kova_alloc((path.len + 1) * sizeof *text, at);
    wchar_t *const cwd = base == NULL ? kova_wide_cwd(at) : NULL;
    if (base == NULL) under = wcslen(cwd);
    void *job = NULL;
    const size_t n = kova_wide_units(path.ptr, path.len, text, path.len + 1);
    if (n != SIZE_MAX) {
        for (size_t i = 0; i < n; i++)
            if (text[i] == '/') text[i] = '\\';
        // `\??\UNC\` before it all, and a `\` after the directory, after the last name and for the NUL.
        job = kova_alloc(size + sizeof(struct kova_path) + (8 + under + n + 4) * sizeof *text, at);
        struct kova_path *const to = (void *)((char *)job + size);
        *to = (struct kova_path){0};
        const wchar_t *names = kova_path_root(to, text);
        bool ok = true;
        if (names == NULL) {
            names = text;
            ok = !kova_wide_drive(text);
            if (base != NULL) {
                kova_path_put(to, base->at, text[0] == '\\' ? base->root : under);
                to->root = base->root;
                if (to->units > to->root) kova_path_put(to, L"\\", 1);
            } else {
                const wchar_t *const rest = kova_path_root(to, cwd);
                ok = ok && rest != NULL && !to->literal && (text[0] == '\\' || kova_path_names(to, rest));
            }
        }
        ok = ok && (to->literal || kova_path_names(to, names));
        if (to->units > to->root && !to->literal) to->units--;
        to->at[to->units] = 0;
        if (!ok || to->units > KOVA_PATH_MAX) {
            free(job);
            job = NULL;
        }
    }
    if (job != NULL) *failure = 0;
    free(cwd);
    free(text);
    return job;
}

static struct kova_path *kova_path_new(kova_string path, uint8_t *failure, const char *at) {
    return kova_path_job(0, path, NULL, 0, failure, at);
}

// Where the last name of the first `n` units of `p` starts, which isn't a root.
static size_t kova_path_last(const struct kova_path *p, size_t n) {
    while (n > p->root && p->at[n - 1] != '\\') n--;
    return n;
}

// How much of `p` is the directory that its first `units` are in. A root is its own.
static size_t kova_path_above(const struct kova_path *p, size_t units) {
    const size_t last = kova_path_last(p, units);
    return last > p->root ? last - 1 : p->root;
}

// One name in an open directory, never a path, which could lead out of it; `.` is the directory itself, no name. NULL
// for anything else.
static void *kova_entry_job(size_t size, kova_string name, const char *at) {
    if (name.len == 0 || name.len > 4 * KOVA_PATH_MAX || (name.len == 2 && memcmp(name.ptr, "..", 2) == 0)) return NULL;
    void *const job = kova_alloc(size + sizeof(struct kova_path) + (name.len + 1) * sizeof(wchar_t), at);
    struct kova_path *const to = (void *)((char *)job + size);
    *to = (struct kova_path){0}; // first: its last bytes are the text's too
    to->units = kova_wide_units(name.ptr, name.len, to->at, name.len + 1);
    if (to->units <= KOVA_PATH_MAX && wcspbrk(to->at, L"/\\:") == NULL) {
        if (to->units == 1 && to->at[0] == '.') to->units = 0;
        return job;
    }
    free(job);
    return NULL;
}

static struct kova_path *kova_entry_new(kova_string name, const char *at) {
    return kova_entry_job(0, name, at);
}

// The `n` units of a path of Windows' own as Kova writes one: `/` between names, a drive in upper case, and without the
// `\\?\` in front where a path can do without. Into `*out`, an owned string.
static void kova_path_text(kova_string *out, wchar_t *p, size_t n, const char *at) {
    if (n >= 4 && p[0] == '\\' && (p[1] == '\\' || p[1] == '?') && p[2] == '?' && p[3] == '\\') {
        if (n >= 6 && kova_wide_drive(p + 4)) p += 4, n -= 4;
        else if (n > 8 && _wcsnicmp(p + 4, L"UNC\\", 4) == 0) p += 6, n -= 6, p[0] = '\\';
    }
    if (n >= 2 && kova_wide_drive(p)) p[0] = (wchar_t)(p[0] & ~32);
    for (size_t i = 0; i < n; i++)
        if (p[i] == '\\') p[i] = '/';
    const size_t size = kova_wide_bytes(p, n, NULL);
    uint8_t *const text = kova_alloc(size + 1, at);
    kova_wide_bytes(p, n, text);
    text[size] = 0;
    kova_drop_string(out);
    *out = (kova_string){text, size, size + 1};
}

// ── The open ────────────────────────────────────────────────────────────────────────────────

enum kova_links {
    KOVA_LINKS_FOLLOWED, // each link on the way and at the last name
    KOVA_LINK_ITSELF, // one at the last name is opened, not what it leads to; so with a new file one there is a collision
    KOVA_LINK_REFUSED, // `KOVA_STATUS_LINK_MET`: for one name in an open directory
};

struct kova_opening {
    HANDLE in; // the directory the name is in, or NULL for a whole path
    const wchar_t *at;
    size_t units; // 0: the directory `in` itself, opened again
    ACCESS_MASK access; // beside reading the attributes
    ULONG how; // `FILE_OPEN`, where it is 0
    ULONG options;
    ULONG attributes;
    PSECURITY_DESCRIPTOR rules;
    enum kova_links links;
    bool overlapped; // for its bytes, whose reads and writes a stop can end
};

// Every handle shares reading, writing and removal, as POSIX has no other way, and no child inherits it. `*made`, unless
// `made` is NULL: whether the file is new.
static NTSTATUS kova_nt_open(HANDLE *out, bool *made, struct kova_opening o) {
    UNICODE_STRING name = {(USHORT)(o.units * sizeof(wchar_t)), (USHORT)(o.units * sizeof(wchar_t)), (PWSTR)o.at};
    OBJECT_ATTRIBUTES what;
    InitializeObjectAttributes(&what, &name, OBJ_CASE_INSENSITIVE | (o.links == KOVA_LINK_REFUSED ? OBJ_DONT_REPARSE : 0u), o.in, o.rules);
    IO_STATUS_BLOCK io = {0};
    *out = NULL;
    NTSTATUS s = NtCreateFile(out, o.access | FILE_READ_ATTRIBUTES | SYNCHRONIZE, &what, &io, NULL,
                              o.attributes == 0 ? FILE_ATTRIBUTE_NORMAL : o.attributes,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, o.how == 0 ? FILE_OPEN : o.how,
                              o.options | (o.links == KOVA_LINK_ITSELF ? FILE_OPEN_REPARSE_POINT : 0u) |
                                  (o.overlapped ? 0u : FILE_SYNCHRONOUS_IO_NONALERT), NULL, 0);
    if (s == KOVA_STATUS_LINK_DENIED && o.links == KOVA_LINK_REFUSED) s = KOVA_STATUS_LINK_MET;
    if (made != NULL) *made = NT_SUCCESS(s) && io.Information == FILE_CREATED;
    return s;
}

// The first `units` of `p`, opened.
static NTSTATUS kova_path_open(HANDLE *out, const struct kova_path *p, size_t units, struct kova_opening o) {
    o.at = p->at;
    o.units = units;
    return kova_nt_open(out, NULL, o);
}

// The failure of a call that took the path `p`. Where a name before the last is a file's, Windows says that the path
// isn't there; that is 9, not a directory.
static uint8_t kova_path_failure(NTSTATUS s, const struct kova_path *p) {
    if (s != KOVA_STATUS_PATH_NOT_FOUND || p->literal) return kova_status_failure(s);
    for (size_t n = kova_path_above(p, p->units); n > p->root; n = kova_path_above(p, n)) {
        HANDLE h;
        const NTSTATUS found = kova_path_open(&h, p, n, (struct kova_opening){.options = FILE_DIRECTORY_FILE});
        if (NT_SUCCESS(found)) CloseHandle(h);
        if (found == KOVA_STATUS_NOT_A_DIRECTORY) return 9;
        if (NT_SUCCESS(found)) break;
    }
    return 5;
}
