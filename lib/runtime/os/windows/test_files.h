// Tests of files on Windows (`KOVA_TEST_FILES` in `os/conformance_test.c`): its names, its links, what others have open,
// who may do what, and what a stop ends.

// ── What the tests share ────────────────────────────────────────────────────────────────────
static int32_t file_open(kova_string path, uint8_t how) {
    return kova_native_os_open(NULL, &path, how, 0666, &read_kind, here);
}

static void file_put(kova_string path, const char *content) {
    int32_t fd = file_open(path, 1);
    CHECK(fd >= 3);
    if (fd < 3) return;
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES(content, strlen(content)), here) == 0);
    kova_os_close(NULL, fd, here);
}

// The rest of the open file `fd`, which it closes.
static bool rest_is(int32_t fd, const char *content) {
    kova_string got = {0};
    if (fd < 3) return false;
    const bool ok = kova_os_read_all(NULL, &fd, KOVA_READ_UNCLASSIFIED, 1 << 20, &got, here) == 0 && same(got, content);
    kova_drop_string(&got);
    kova_os_close(NULL, fd, here);
    return ok;
}

static bool file_is(kova_string path, const char *content) {
    return rest_is(file_open(path, 0), content);
}

// `fs::Kind`'s number of what is at the path, itself or where it leads; 100 more than the failure.
static uint8_t kind_of(kova_string path, bool follow) {
    uint8_t kind = 0;
    uint64_t size;
    uint32_t mode, nanos;
    int64_t seconds;
    const uint8_t failure = kova_native_os_stat(&path, follow, &kind, &size, &mode, &seconds, &nanos, here);
    return failure != 0 ? (uint8_t)(100 + failure) : kind;
}

static uint32_t mode_of(kova_string path) {
    uint64_t size;
    uint32_t mode = 0;
    int64_t seconds;
    return stat_kind(path, &size, &mode, &seconds) < 100 ? mode : UINT32_MAX;
}

// How many names the directory holds, and whether `name` is one, of the kind `kind`.
static size_t names_in(kova_string path, const char *name, uint8_t kind) {
    kova_string all = KOVA_STRING("", 0);
    size_t n = 0;
    bool found = name == NULL;
    CHECK(kova_native_os_readdir(&path, &all, here) == 0);
    for (size_t at = 0; at < all.len; n++) {
        const char *const entry = (const char *)all.ptr + at;
        found = found || (strcmp(entry + 1, name) == 0 && entry[0] == (char)kind);
        at += strlen(entry + 1) + 2;
    }
    kova_drop_string(&all);
    CHECK(found);
    return n;
}

static bool dir_made(kova_string path) {
    return kova_native_os_mkdir(&path, 0777, here) == 0;
}

static int32_t dir_open(kova_string path) {
    return kova_native_os_open_entry(NULL, NULL, -1, &path, 0, here);
}

static uint8_t removed(kova_string path) {
    return kova_native_os_remove(&path, here);
}

// Makes a junction of the empty directory at `path`.
static void junction_set(kova_string path, kova_string target) {
    uint8_t failure;
    struct kova_path *const p = kova_path_new(path, &failure, here), *const to = kova_path_new(target, &failure, here);
    struct {
        uint32_t tag;
        uint16_t size, reserved, target_at, target_size, shown_at, shown_size;
        wchar_t names[1024];
    } link = {.tag = IO_REPARSE_TAG_MOUNT_POINT};
    HANDLE h;
    CHECK(p != NULL && to != NULL && to->units < 1000);
    memcpy(link.names, to->at, to->units * sizeof(wchar_t));
    link.target_size = (uint16_t)(to->units * sizeof(wchar_t));
    link.shown_at = (uint16_t)(link.target_size + sizeof(wchar_t));
    link.size = (uint16_t)(8 + link.shown_at + sizeof(wchar_t));
    CHECK(NT_SUCCESS(kova_path_open(&h, p, p->units, (struct kova_opening){.access = FILE_WRITE_DATA, .options = FILE_DIRECTORY_FILE, .links = KOVA_LINK_ITSELF})));
    IO_STATUS_BLOCK io;
    CHECK(NT_SUCCESS(NtFsControlFile(h, NULL, NULL, NULL, &io, 0x000900a4, &link, 8u + link.size, NULL, 0))); // `FSCTL_SET_REPARSE_POINT`
    CloseHandle(h);
    free(p);
    free(to);
}

// A junction, which leads to a directory as a link does and which any user may make.
static void junction_new(kova_string path, kova_string target) {
    CHECK(dir_made(path));
    junction_set(path, target);
}

// Whether this process may follow `junction`, which leads to a directory; under OpenSSH's server it may not. Then it is
// `PermissionDenied`, and everything that follows none works all the same.
static bool junction_followed(kova_string junction) {
    if (kind_of(junction, true) != 106) return true;
    printf("a junction followed: left out, %s\n", "Windows lets this process follow none");
    CHECK(file_open(junction, 0) == -6);
    return false;
}

// A file as another program may open it, for as long as it runs: shared for `share` alone.
static HANDLE theirs(const char *path, DWORD access, DWORD share) {
    const HANDLE h = CreateFileA(path, access, share, NULL, OPEN_EXISTING, 0, NULL);
    CHECK(h != INVALID_HANDLE_VALUE);
    return h;
}

// Whether a second run of `body` leaves no more handles open than the first, which may start what stays.
static void no_handle_left(void (*body)(void)) {
    body();
    const int before = descriptors();
    body();
    CHECK(descriptors() == before);
}

// ── Names ───────────────────────────────────────────────────────────────────────────────────
static void names_body(void) {
    if (!dir_new()) return;
    char a[600], b[600];
    // Each means itself, though Win32 reads some as devices and drops the end of others, and one is no UTF-16.
    static const char *const names[] = {
        "nul", "con", "aux.txt", "COM1", "end.", "end ", "...", " start", "half\xed\xa0\x80", "\xed\xbf\xbf", "\xf0\x9f\x98\x80", "\xc3\xa4 \xe6\x97\xa5",
    };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        const kova_string file = in_dir(a, sizeof a, names[i]);
        file_put(file, names[i]);
        CHECK(kind_of(file, true) == 1 && file_is(file, names[i]));
        CHECK(names_in(text(dir), names[i], 1) == 1);
        const kova_string moved = in_dir(b, sizeof b, "moved");
        CHECK(kova_native_os_rename(&file, &moved, here) == 0 && kova_native_os_rename(&moved, &file, here) == 0);
        kova_string real = KOVA_STRING("", 0);
        CHECK(kova_native_os_realpath(&file, &real, here) == 0 && real.len > strlen(names[i]) &&
              memcmp(real.ptr + real.len - strlen(names[i]), names[i], strlen(names[i])) == 0);
        kova_drop_string(&real);
        CHECK(removed(file) == 0 && kind_of(file, true) == 105);
    }
    // What Windows would read as something else than a name, and what no name can hold.
    static const char *const wrong[] = {"file:stream", "file::$DATA", "what?", "a*", "a|b", "\xff", "\xed\xa0\x80\xed\xb0\x80", "\xc0\xaf"};
    for (size_t i = 0; i < sizeof wrong / sizeof *wrong; i++) CHECK(file_open(in_dir(a, sizeof a, wrong[i]), 1) == -4);
    CHECK(file_open(text("C:file"), 1) == -4 && file_open(text("C:"), 0) == -4 && file_open(KOVA_STRING("a\0b", 3), 1) == -4);
    CHECK(names_in(text(dir), NULL, 0) == 0);
    // One name for either case, kept as it was given.
    file_put(in_dir(a, sizeof a, "Case"), "one");
    CHECK(file_is(in_dir(a, sizeof a, "cASE"), "one") && file_open(in_dir(a, sizeof a, "case"), 3) == -7);
    CHECK(kova_native_os_rename(REF(in_dir(a, sizeof a, "Case")), REF(in_dir(b, sizeof b, "case")), here) == 0);
    CHECK(names_in(text(dir), "case", 1) == 1 && file_is(in_dir(a, sizeof a, "Case"), "one"));
    // `.` and `..` go as text, over a name that isn't there too, and no further than the root.
    CHECK(file_is(in_dir(a, sizeof a, "missing/../case"), "one") && file_is(in_dir(a, sizeof a, ".//./case"), "one"));
    CHECK(kind_of(text("C:/../.."), true) == 2);
    in_dir(a, sizeof a, "case");
    for (char *p = a; *p != 0; p++)
        if (*p == '/') *p = '\\';
    CHECK(file_is(text(a), "one"));
    // From the current directory, and from its drive's root.
    wchar_t before[MAX_PATH], now[600];
    const DWORD n = GetCurrentDirectoryW(MAX_PATH, before);
    const bool entered = n != 0 && n < MAX_PATH && kova_wide(dir, now, 600) && SetCurrentDirectoryW(now);
    CHECK(entered);
    if (!entered) {
        CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
        return;
    }
    CHECK(file_is(text("case"), "one") && file_is(text("./x/../case"), "one") && file_open(text("case/"), 0) == -9);
    CHECK(kind_of(text("/"), true) == 2 && kind_of(text("."), true) == 2);
    in_dir(a, sizeof a, "case");
    CHECK(file_is(text(a + 2), "one"));
    kova_string cwd = KOVA_STRING("", 0);
    CHECK(kova_os_cwd(&cwd, here) == 0 && cwd.len > 3 && cwd.ptr[1] == ':' && cwd.ptr[2] == '/' && memchr(cwd.ptr, '\\', cwd.len) == NULL);
    bool one = false;
    CHECK(kova_native_os_same_file(&cwd, REF(text(dir)), &one, here) == 0 && one);
    kova_drop_string(&cwd);
    // Even a bare reserved name can come from a directory listing.
    CHECK(dir_made(text("sub")));
    static const struct { const char *path, *parent, *name; } reserved[] = {
        {"NUL", ".", "NUL"}, {"nul", ".", "nul"}, {"sub/NUL", "sub", "NUL"}, {"NUL.txt", ".", "NUL.txt"}, {"CON", ".", "CON"},
    };
    for (size_t i = 0; i < sizeof reserved / sizeof *reserved; i++) {
        const kova_string file = text(reserved[i].path), moved = text("moved");
        file_put(file, "first");
        names_in(text(reserved[i].parent), reserved[i].name, 1);
        CHECK(file_is(file, "first"));
        file_put(moved, "second");
        CHECK(kova_native_os_rename(&moved, &file, here) == 0 && file_is(file, "second"));
        CHECK(removed(file) == 0 && kind_of(file, true) == 105);
    }
    CHECK(SetCurrentDirectoryW(before));
    // A device only by its own name.
    file_put(text("//./NUL"), "gone");
    CHECK(file_is(text("//./nul"), "") && kind_of(text("//./NUL"), true) == 4);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_names(void) {
    no_handle_left(names_body);
}

static void long_body(void) {
    if (!dir_new()) return;
    char path[4096], again[4096], name[61] = {0};
    memset(name, 'n', 60);
    size_t n = (size_t)snprintf(path, sizeof path, "%s", dir);
    for (int i = 0; i < 40; i++) n += (size_t)snprintf(path + n, sizeof path - n, "/%s", name);
    CHECK(dir_made(text(path)) && dir_made(text(path)) && kind_of(text(path), true) == 2);
    snprintf(path + n, sizeof path - n, "/file");
    file_put(text(path), "deep");
    CHECK(file_is(text(path), "deep"));
    kova_string real = KOVA_STRING("", 0);
    bool one = false;
    CHECK(kova_native_os_realpath(REF(text(path)), &real, here) == 0 && real.len >= n + 5);
    CHECK(kova_native_os_same_file(&real, REF(text(path)), &one, here) == 0 && one);
    kova_drop_string(&real);
    snprintf(again, sizeof again, "%.*s/moved", (int)n, path);
    CHECK(kova_native_os_rename(REF(text(path)), REF(text(again)), here) == 0 && file_is(text(again), "deep"));
    int32_t d;
    kova_string leaf = KOVA_STRING("", 0), temp = KOVA_STRING("", 0);
    const int32_t fd = kova_native_os_draft_open(REF(text(again)), false, 0666, &d, &leaf, &temp, here);
    CHECK(fd >= 3 && kova_native_os_draft_finish(fd, d, &leaf, false, 0666, &temp, here) == 0);
    if (fd >= 3) kova_native_os_draft_drop(NULL, fd, d, &temp, here);
    kova_drop_string(&leaf);
    kova_drop_string(&temp);
    // Past 255 units of a name, and past 32,766 of a path.
    char wide[300];
    memset(wide, 'w', sizeof wide);
    wide[299] = 0;
    CHECK(file_open(in_dir(path, sizeof path, wide), 1) == -4);
    static char whole[40000];
    memset(whole, 'x', sizeof whole - 1);
    memcpy(whole, "C:/", 3);
    CHECK(file_open(text(whole), 0) == -4);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0 && kind_of(text(dir), true) == 105);
}

static void test_file_long_paths(void) {
    no_handle_left(long_body);
}

// ── Links ───────────────────────────────────────────────────────────────────────────────────
static void links_body(void) {
    if (!dir_new()) return;
    char a[600], b[600], c[600];
    CHECK(dir_made(in_dir(a, sizeof a, "out/side")) && dir_made(in_dir(a, sizeof a, "tree/sub")));
    file_put(in_dir(a, sizeof a, "out/side/kept"), "kept");
    file_put(in_dir(a, sizeof a, "out/kept"), "kept");
    const kova_string junction = in_dir(a, sizeof a, "tree/junction");
    junction_new(junction, in_dir(b, sizeof b, "out"));
    const bool followed = junction_followed(junction);
    CHECK(kind_of(junction, false) == 3 && (!followed || kind_of(junction, true) == 2) && names_in(in_dir(c, sizeof c, "tree"), "junction", 3) == 2);
    kova_string target = KOVA_STRING("", 0);
    bool one = false;
    CHECK(kova_native_os_readlink(&junction, &target, here) == 0 && kova_native_os_same_file(&target, REF(text(b)), &one, here) == 0 && one);
    CHECK(kova_native_os_readlink(REF(text(b)), &target, here) == 5);
    kova_drop_string(&target);
    // A path goes through it; a name in an open directory doesn't, nor does a walk.
    CHECK(!followed || file_is(in_dir(c, sizeof c, "tree/junction/kept"), "kept"));
    const int32_t tree = dir_open(in_dir(c, sizeof c, "tree"));
    CHECK(tree >= 3);
    CHECK(kova_native_os_open_entry(NULL, NULL, tree, REF(text("junction")), 0, here) == -9);
    CHECK(kova_native_os_open_entry(NULL, NULL, tree, REF(text("junction")), 1, here) == -4);
    CHECK(kova_native_os_open_entry(NULL, NULL, tree, REF(text("junction/kept")), 1, here) == -4);
    CHECK(kova_native_os_open_entry(NULL, NULL, tree, REF(text("junction\\kept")), 1, here) == -4);
    CHECK(kova_native_os_open_entry(NULL, NULL, tree, REF(text("..")), 0, here) == -4);
    kova_os_close(NULL, tree, here);
    void *walk = NULL;
    kova_string at = KOVA_STRING("", 0);
    uint8_t kind = 0;
    size_t depth, met = 0;
    CHECK(kova_native_os_walk_open(NULL, NULL, REF(text(dir)), &walk, here) == 0);
    while (walk != NULL) {
        CHECK(kova_os_walk_next(&walk, NULL, NULL, &at, &kind, &depth, here) == 0);
        met += walk != NULL;
    }
    kova_drop_string(&at);
    CHECK(met == 7);
    // Neither removes what a link leads to.
    CHECK(kova_native_os_remove_tree(REF(in_dir(c, sizeof c, "tree")), here) == 0 && kind_of(text(c), false) == 105);
    CHECK(file_is(in_dir(c, sizeof c, "out/kept"), "kept") && file_is(in_dir(c, sizeof c, "out/side/kept"), "kept"));
    junction_new(junction, text(b));
    CHECK(removed(junction) == 0 && file_is(text(c), "kept"));
    // One to nothing is there itself.
    junction_new(junction, in_dir(c, sizeof c, "nothing"));
    CHECK(kind_of(junction, false) == 3);
    CHECK(kind_of(junction, true) == (followed ? 105 : 106));
    CHECK(file_open(junction, 0) == (followed ? -5 : -6));
    CHECK(kova_native_os_remove_tree(&junction, here) == 0 && kind_of(junction, false) == 105);
    if (links_made(in_dir(a, sizeof a, "link"))) {
        // A target is read back as it was written, and a second link to the same is no failure.
        CHECK(link_to("out/side", a) == 0);
        CHECK(link_to("out/side", a) == 0);
        CHECK(link_to("out/other", a) == 7);
        CHECK(kova_native_os_readlink(REF(text(a)), &target, here) == 0 && same(target, "out/side"));
        kova_drop_string(&target);
        CHECK(file_is(in_dir(c, sizeof c, "link/kept"), "kept"));
        CHECK(kova_native_os_remove_tree(REF(text(a)), here) == 0 && file_is(in_dir(c, sizeof c, "out/side/kept"), "kept"));
    }
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

// An open directory that someone makes a junction of leads nowhere else.
static void held_body(void) {
    if (!dir_new()) return;
    char a[600], b[600], c[600];
    CHECK(dir_made(in_dir(a, sizeof a, "out")) && dir_made(in_dir(b, sizeof b, "held")) && dir_made(in_dir(c, sizeof c, "other")));
    file_put(in_dir(c, sizeof c, "out/file"), "outside");
    file_put(in_dir(c, sizeof c, "other/file"), "mine");
    const int32_t held = dir_open(text(b)), other = dir_open(in_dir(c, sizeof c, "other"));
    junction_set(text(b), text(a));
    CHECK(kova_native_os_open_entry(NULL, NULL, held, REF(text("file")), 1, here) < 0);
    CHECK(kova_native_os_open_entry(NULL, NULL, held, REF(text("new")), 2, here) < 0);
    CHECK(kova_native_os_edit_entry(held, REF(text("file")), 1, here) != 0);
    CHECK(kova_native_os_edit_entry(held, REF(text("new")), 0, here) != 0);
    CHECK(kova_native_os_link_entry(other, REF(text("file")), held, REF(text("new")), here) != 0);
    CHECK(kova_native_os_move_entry(other, REF(text("file")), held, REF(text("new")), false, here) != 0);
    CHECK(kova_native_os_move_entry(other, REF(text("file")), held, REF(text("file")), true, here) != 0);
    kova_os_close(NULL, held, here);
    kova_os_close(NULL, other, here);
    CHECK(names_in(text(a), "file", 1) == 1 && file_is(in_dir(c, sizeof c, "out/file"), "outside"));
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_dir_held(void) {
    no_handle_left(held_body);
}

static void test_file_links(void) {
    no_handle_left(links_body);
}

// Puts a junction in a directory's place while the tree both are in is removed.
struct swap {
    char from[600], aside[600], junction[600];
    HANDLE go;
};

static void *swap_main(void *data) {
    struct swap *const s = data;
    WaitForSingleObject(s->go, INFINITE);
    // Refused while the directory has something open.
    for (int i = 0; i < 2000 && kova_native_os_rename(REF(text(s->from)), REF(text(s->aside)), here) != 0; i++) {}
    (void)kova_native_os_rename(REF(text(s->junction)), REF(text(s->from)), here);
    return NULL;
}

static void test_file_tree_swapped(void) {
    if (!dir_new()) return;
    char a[600], name[64];
    static struct swap s;
    s.go = CreateEventW(NULL, TRUE, FALSE, NULL);
    in_dir(s.from, sizeof s.from, "tree/sub/inner");
    in_dir(s.aside, sizeof s.aside, "aside");
    in_dir(s.junction, sizeof s.junction, "junction");
    CHECK(dir_made(in_dir(a, sizeof a, "out")));
    for (int i = 0; i < 20; i++) {
        snprintf(name, sizeof name, "out/%d", i);
        file_put(in_dir(a, sizeof a, name), "kept");
    }
    // The removal starts later while the swap comes too late, and earlier once it has come, so that the two stay close
    // however long this machine takes to wake a thread.
    const ULONGLONG from = GetTickCount64();
    uint64_t wait = 0;
    int swapped = 0;
    for (int round = 0; round < 300 || swapped == 0; round++) {
        const ULONGLONG passed = GetTickCount64() - from;
        if (passed > (swapped == 0 ? 60000 : 5000)) break;
        CHECK(dir_made(text(s.from)));
        for (int i = 0; i < 20; i++) {
            snprintf(name, sizeof name, "tree/sub/inner/%d", i);
            file_put(in_dir(a, sizeof a, name), "");
        }
        junction_new(text(s.junction), in_dir(a, sizeof a, "out"));
        ResetEvent(s.go);
        pthread_t id;
        CHECK(pthread_create(&id, NULL, swap_main, &s) == 0);
        SetEvent(s.go);
        for (const uint64_t late = kova_sys_monotonic() + wait; kova_sys_monotonic() < late;) {}
        (void)kova_native_os_remove_tree(REF(in_dir(a, sizeof a, "tree")), here);
        CHECK(pthread_join(id, NULL) == 0);
        const bool came = kind_of(text(s.aside), false) == 2;
        swapped += came;
        wait = came ? wait - wait / 4 : wait + wait / 2 + MS / 500;
        CHECK(names_in(in_dir(a, sizeof a, "out"), NULL, 0) == 20);
        CHECK(kova_native_os_remove_tree(REF(in_dir(a, sizeof a, "tree")), here) == 0);
        CHECK(removed(text(s.junction)) == 0 && kova_native_os_remove_tree(REF(text(s.aside)), here) == 0);
        if (failures != 0) break;
    }
    CHECK(swapped != 0);
    CloseHandle(s.go);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

// ── What others have open ───────────────────────────────────────────────────────────────────
static void open_body(void) {
    if (!dir_new()) return;
    char a[600], b[600];
    const kova_string file = in_dir(a, sizeof a, "file"), other = in_dir(b, sizeof b, "other");
    // Replaced and removed while a reader has it, who still reads what was there; the name is free at once.
    file_put(file, "old");
    file_put(other, "new");
    int32_t reader = file_open(file, 0);
    CHECK(kova_native_os_rename(&other, &file, here) == 0 && file_is(file, "new") && kind_of(other, true) == 105);
    CHECK(rest_is(reader, "old"));
    reader = file_open(file, 0);
    CHECK(removed(file) == 0 && kind_of(file, true) == 105);
    const int32_t again = file_open(file, 3);
    CHECK(again >= 3 && rest_is(reader, "new"));
    kova_os_close(NULL, again, here);
    // One that a program doesn't share is refused, as long as it has it.
    file_put(file, "theirs");
    file_put(other, "new");
    HANDLE h = theirs(a, GENERIC_READ, FILE_SHARE_READ);
    CHECK(kova_native_os_rename(&other, &file, here) == 6 && removed(file) == 6 && file_open(file, 1) == -6);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 6);
    CHECK(file_is(file, "theirs") && kind_of(other, true) == 105);
    CloseHandle(h);
    // Read-only, which stops neither: the name is the directory's.
    CHECK(kova_native_os_chmod(&file, 0444, here) == 0 && mode_of(file) == 0444 && file_open(file, 2) == -6);
    file_put(other, "new");
    CHECK(kova_native_os_rename(&other, &file, here) == 0 && file_is(file, "new"));
    CHECK(kova_native_os_chmod(&file, 0444, here) == 0 && removed(file) == 0);
    // Nor is a program that runs written, removed or replaced, though its name may change.
    wchar_t self[MAX_PATH], copy[600];
    STARTUPINFOW start = {.cb = sizeof start};
    PROCESS_INFORMATION runs;
    CHECK(GetModuleFileNameW(NULL, self, MAX_PATH) < MAX_PATH && kova_wide(a, copy, 600) && CopyFileW(self, copy, FALSE));
    const bool ran = CreateProcessW(copy, NULL, NULL, NULL, FALSE, CREATE_SUSPENDED, NULL, NULL, &start, &runs);
    CHECK(ran);
    if (ran) {
        file_put(other, "new");
        CHECK(file_open(file, 1) == -6 && removed(file) == 6);
        CHECK(kova_native_os_rename(&other, &file, here) == 6 && kind_of(other, true) == 1 && removed(other) == 0);
        CHECK(kova_native_os_rename(&file, &other, here) == 0 && kova_native_os_rename(&other, &file, here) == 0);
        CHECK(TerminateProcess(runs.hProcess, 0) && WaitForSingleObject(runs.hProcess, INFINITE) == WAIT_OBJECT_0);
        CloseHandle(runs.hThread);
        CloseHandle(runs.hProcess);
        for (int tries = 200; removed(file) != 0 && tries > 0; tries--) pause_ms(10); // Windows is done with it a moment later
    }
    // A file and a directory never take each other's place, nor does a directory go into itself.
    file_put(file, "file");
    CHECK(dir_made(other) && kova_native_os_rename(&file, &other, here) == 8 && kova_native_os_rename(&other, &file, here) == 9);
    char inside[600], full[600];
    CHECK(kova_native_os_rename(&other, REF(in_dir(inside, sizeof inside, "other/inside")), here) == 4);
    CHECK(dir_made(in_dir(full, sizeof full, "full/x")) && kova_native_os_rename(&other, REF(in_dir(full, sizeof full, "full")), here) == 16);
    CHECK(removed(in_dir(full, sizeof full, "full/x")) == 0 && kova_native_os_rename(&other, REF(in_dir(full, sizeof full, "full")), here) == 0);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_open_elsewhere(void) {
    no_handle_left(open_body);
}

// ── An open directory ───────────────────────────────────────────────────────────────────────
static void entries_body(void) {
    if (!dir_new()) return;
    char a[600];
    CHECK(dir_made(in_dir(a, sizeof a, "one")) && dir_made(in_dir(a, sizeof a, "two")));
    const int32_t top = dir_open(text(dir)), one = kova_native_os_open_entry(NULL, NULL, top, REF(text("one")), 0, here), two = dir_open(text(a));
    CHECK(top >= 3 && one >= 3 && two >= 3 && cloexec(one));
    int32_t fd = kova_native_os_open_entry(NULL, NULL, one, REF(text("file")), 2, here);
    CHECK(fd >= 3 && kova_native_os_file_write_ref(NULL, &fd, BYTES("content", 7), here) == 0);
    kova_os_close(NULL, fd, here);
    CHECK(kova_native_os_open_entry(NULL, NULL, one, REF(text("file")), 2, here) == -7);
    CHECK(kova_native_os_open_entry(NULL, NULL, one, REF(text("file")), 0, here) == -9);
    CHECK(kova_native_os_open_entry(NULL, NULL, one, REF(text("missing")), 1, here) == -5);
    CHECK(kova_native_os_open_entry(NULL, NULL, top, REF(text("two")), 1, here) == -8);
    // A name that Windows would read as a stream's, or as one of another directory, is none.
    const kova_string wrong[] = {text("file:s"), text("file::$DATA"), text(".\\file"), text("..\\two"), text("../two"), text(".."), KOVA_STRING("file\0x", 6), text("")};
    for (size_t i = 0; i < sizeof wrong / sizeof *wrong; i++) {
        for (uint8_t how = 0; how < 3; how++) {
            CHECK(kova_native_os_open_entry(NULL, NULL, one, &wrong[i], how, here) == -4);
            CHECK(kova_native_os_edit_entry(one, &wrong[i], how, here) == 4);
        }
        CHECK(kova_native_os_move_entry(one, REF(text("file")), two, &wrong[i], true, here) == 4);
        CHECK(kova_native_os_move_entry(one, &wrong[i], two, REF(text("x")), true, here) == 4);
    }
    // A second name for the file, then the first moved: never over another unless asked to.
    CHECK(kova_native_os_link_entry(one, REF(text("file")), two, REF(text("linked")), here) == 0);
    CHECK(kova_native_os_link_entry(one, REF(text("file")), two, REF(text("linked")), here) == 7);
    CHECK(kova_native_os_link_entry(top, REF(text("one")), two, REF(text("dir")), here) == 6);
    CHECK(kova_native_os_link_entry(one, REF(text("file")), two, REF(text("../out")), here) == 4);
    CHECK(kova_native_os_move_entry(one, REF(text("file")), two, REF(text("linked")), false, here) == 7);
    CHECK(kova_native_os_move_entry(one, REF(text("file")), one, REF(text("FILE")), false, here) == KOVA_SAME_DIRECTORY);
    CHECK(kova_native_os_move_entry(one, REF(text("file")), two, REF(text("moved")), false, here) == 0);
    CHECK(rest_is(kova_native_os_open_entry(NULL, NULL, two, REF(text("moved")), 1, here), "content"));
    CHECK(kova_native_os_move_entry(two, REF(text("moved")), one, REF(text("file")), true, here) == 0);
    CHECK(kova_native_os_move_entry(one, REF(text("missing")), two, REF(text("moved")), false, here) == 5);
    kova_string all = KOVA_STRING("", 0);
    for (int i = 0; i < 2; i++) CHECK(kova_native_os_readdir_entry(two, &all, here) == 0 && all.len == 8 && memcmp(all.ptr, "\1linked", 8) == 0);
    kova_drop_string(&all);
    // Made (0), a file removed (1), a directory removed (2).
    CHECK(kova_native_os_edit_entry(two, REF(text("sub")), 0, here) == 0 && kova_native_os_edit_entry(two, REF(text("sub")), 0, here) == 7);
    CHECK(kova_native_os_edit_entry(two, REF(text("sub")), 1, here) == 8 && kova_native_os_edit_entry(two, REF(text("linked")), 2, here) == 9);
    CHECK(kova_native_os_edit_entry(top, REF(text("two")), 2, here) == 16);
    CHECK(kova_native_os_edit_entry(two, REF(text("sub")), 2, here) == 0 && kova_native_os_edit_entry(two, REF(text("linked")), 1, here) == 0);
    CHECK(kova_native_os_edit_entry(two, REF(text("linked")), 1, here) == 5);
    // It is the directory, whatever its name comes to be; that can change while nothing under it is open.
    kova_os_close(NULL, one, here);
    kova_os_close(NULL, top, here);
    char b[600];
    CHECK(kova_native_os_rename(REF(in_dir(a, sizeof a, "two")), REF(in_dir(b, sizeof b, "three")), here) == 0);
    fd = kova_native_os_open_entry(NULL, NULL, two, REF(text("late")), 2, here);
    CHECK(fd >= 3);
    kova_os_close(NULL, fd, here);
    CHECK(kind_of(in_dir(b, sizeof b, "three/late"), true) == 1);
    kova_os_close(NULL, two, here);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_entries(void) {
    no_handle_left(entries_body);
}

// ── Reads, writes and stops ─────────────────────────────────────────────────────────────────
static void bytes_body(void) {
    if (!dir_new()) return;
    char a[600], buf[16] = {0};
    const kova_string file = in_dir(a, sizeof a, "file");
    int32_t fd = file_open(file, 5);
    CHECK(fd >= 3);
    if (fd < 3) return;
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("0123456789", 10), here) == 0);
    CHECK(kova_native_os_write_at_ref(NULL, NULL, &fd, 3, BYTES("abc", 3), here) == 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, fd, 2, &(struct kova_native_mut_bytes){(uint8_t *)buf, 5}, here) == 0 && memcmp(buf, "2abc6", 5) == 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, fd, 8, &(struct kova_native_mut_bytes){(uint8_t *)buf, 5}, here) == KOVA_UNEXPECTED_EOF);
    // None of that moved the place of what goes on after the last.
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("!", 1), here) == 0);
    uint64_t dev, ino, size = 0, before;
    int64_t atime = 0, mtime = 0, ctime = 0, now = 0;
    uint32_t nanos;
    CHECK(kova_os_file_snapshot(NULL, fd, &dev, &ino, &size, &atime, &nanos, &mtime, &nanos, &ctime, &nanos, here) == 0 && size == 11);
    before = ino;
    CHECK(kova_os_set_size(NULL, NULL, &fd, 20, here) == 0 && kova_os_sync(fd, here) == 0);
    struct kova_file_mapping map = {0};
    CHECK(kova_os_file_map(NULL, NULL, fd, &map, here) == 0 && map.bytes.count == 20 && memcmp(map.bytes.items, "012abc6789!\0", 12) == 0);
    CHECK(kova_os_set_size(NULL, NULL, &fd, 4, here) == 6);
    kova_os_file_unmap(&map, here);
    CHECK(kova_os_set_size(NULL, NULL, &fd, 4, here) == 0);
    CHECK(kova_os_file_touch_atime(NULL, fd, here) == 0);
    kova_os_wall(NULL, &now, here);
    CHECK(kova_os_file_snapshot(NULL, fd, &dev, &ino, &size, &atime, &nanos, &mtime, &nanos, &ctime, &nanos, here) == 0 && size == 4 && ino == before);
    CHECK(atime > now - 60 && atime < now + 60 && mtime > now - 60 && ctime > now - 60);
    kova_os_close(NULL, fd, here);
    CHECK(file_is(file, "012a"));
    // At the end, whatever another writer put there meanwhile.
    fd = file_open(file, 2);
    int32_t two = file_open(file, 2);
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("x", 1), here) == 0 && kova_native_os_file_write_ref(NULL, &two, BYTES("y", 1), here) == 0);
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("z", 1), here) == 0);
    kova_os_close(NULL, two, here);
    kova_os_close(NULL, fd, here);
    CHECK(file_is(file, "012axyz"));
    // Cut short under a reader, whose place is then past the end; read again once it is longer.
    fd = file_open(file, 5);
    CHECK(kova_native_os_file_write_ref(NULL, &fd, BYTES("012345", 6), here) == 0 && kova_os_set_size(NULL, NULL, &fd, 2, here) == 0);
    const struct kova_native_mut_bytes into = {(uint8_t *)buf, sizeof buf};
    CHECK(kova_native_os_read(NULL, NULL, &fd, false, &into, here) == 0);
    CHECK(kova_native_os_write_at_ref(NULL, NULL, &fd, 0, BYTES("abcdefgh", 8), here) == 0);
    CHECK(kova_native_os_read(NULL, NULL, &fd, false, &into, here) == 2 && memcmp(buf, "gh", 2) == 0);
    // Past 4 GiB, in a file whose hole takes no room on the disk.
    DWORD n;
    OVERLAPPED call = {.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL)};
    if (DeviceIoControl(kova_handle(fd), 0x000900c4, NULL, 0, NULL, 0, NULL, &call) || GetLastError() == ERROR_IO_PENDING) // `FSCTL_SET_SPARSE`
        CHECK(GetOverlappedResult(kova_handle(fd), &call, &n, TRUE));
    CloseHandle(call.hEvent);
    const uint64_t late = (UINT64_C(5) << 30) - 2;
    CHECK(kova_native_os_write_at_ref(NULL, NULL, &fd, late, BYTES("far", 3), here) == 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, fd, late + 1, &(struct kova_native_mut_bytes){(uint8_t *)buf, 2}, here) == 0 && memcmp(buf, "ar", 2) == 0);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, fd, 0, &(struct kova_native_mut_bytes){(uint8_t *)buf, 8}, here) == 0 && memcmp(buf, "abcdefgh", 8) == 0);
    kova_os_close(NULL, fd, here);
    // Times, to the 100 ns that Windows keeps, before 1970 too; one it can't hold is the end of what it can.
    uint8_t kind;
    uint64_t bytes;
    uint32_t mode;
    int64_t seconds;
    const struct { int64_t in; uint32_t nanos; int64_t out; } times[] = {
        {1700000000, 123456789, 1700000000}, {-1, 999999999, -1}, {-11000000000, 100, -11000000000}, {INT64_MIN, 0, -11644473600},
    };
    for (size_t i = 0; i < sizeof times / sizeof *times; i++) {
        CHECK(kova_native_os_set_mtime(&file, times[i].in, times[i].nanos, here) == 0);
        CHECK(kova_native_os_stat(&file, true, &kind, &bytes, &mode, &seconds, &nanos, here) == 0 && seconds == times[i].out);
        if (seconds == times[i].in) CHECK(nanos == times[i].nanos / 100 * 100);
    }
    CHECK(kova_native_os_set_mtime(&file, INT64_MAX, 0, here) == 0 && kova_native_os_set_mtime(REF(text(dir)), 5, 0, here) == 0);
    CHECK(kova_native_os_sync_dir(REF(text(dir)), here) == 0);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_bytes(void) {
    no_handle_left(bytes_body);
}

// A read that waits, as one of a pipe does and one of a file on a dead share: a stop ends it, and once it has returned
// nothing more is written to its bytes.
static void test_file_read_stopped(void) {
    char name[64], win32[64];
    snprintf(name, sizeof name, "//./pipe/kova-conformance-read-%lu", GetCurrentProcessId());
    snprintf(win32, sizeof win32, "\\\\.\\pipe\\%s", name + 9);
    const HANDLE to = CreateNamedPipeA(win32, PIPE_ACCESS_OUTBOUND, PIPE_TYPE_BYTE, 1, 256, 0, 0, NULL);
    CHECK(to != INVALID_HANDLE_VALUE);
    const int32_t fd = file_open(text(name), 0);
    CHECK(fd >= 3 && read_kind == KOVA_READ_UNCLASSIFIED);
    if (fd < 3) return;
    uint8_t buf[4] = {0};
    const struct kova_native_mut_bytes into = {buf, 3};
    for (int i = 0; i < 20; i++) {
        struct kova_stop stop = {.until = kova_sys_monotonic() + (i < 3 ? 30 * MS : (uint64_t)i * MS / 10), .due = KOVA_TIMED_OUT};
        int32_t file = fd;
        CHECK(kova_native_os_read(NULL, &stop, &file, false, &into, here) == -KOVA_TIMED_OUT);
    }
    DWORD n;
    CHECK(WriteFile(to, "abc", 3, &n, NULL) && buf[0] == 0);
    int32_t file = fd;
    const struct kova_stop later = {.until = kova_sys_monotonic() + 5000 * MS, .due = KOVA_TIMED_OUT};
    CHECK(kova_native_os_read(NULL, (void *)&later, &file, false, &into, here) == 3 && memcmp(buf, "abc", 3) == 0);
    CloseHandle(to);
    CHECK(kova_native_os_read(NULL, NULL, &file, false, &into, here) == 0);
    kova_os_close(NULL, fd, here);
    // A write that waits for room, stopped, leaves no call behind that still reads its bytes.
    const HANDLE from = CreateNamedPipeA(win32, PIPE_ACCESS_INBOUND, PIPE_TYPE_BYTE, 1, 256, 256, 0, NULL);
    CHECK(from != INVALID_HANDLE_VALUE);
    file = file_open(text(name), 1);
    CHECK(file >= 3);
    if (file < 3) return;
    static uint8_t many[1 << 16];
    for (int i = 0; i < 20; i++) {
        memset(many, 'a', sizeof many);
        struct kova_stop stop = {.until = kova_sys_monotonic() + (uint64_t)i * MS / 5, .due = KOVA_TIMED_OUT};
        CHECK(kova_native_os_file_write_ref(&stop, &file, BYTES(many, sizeof many), here) == KOVA_TIMED_OUT);
        memset(many, 'b', sizeof many);
    }
    bool clean = true;
    for (DWORD left = 0; PeekNamedPipe(from, NULL, 0, NULL, &left, NULL) && left != 0;) {
        CHECK(ReadFile(from, many, left < sizeof many ? left : sizeof many, &n, NULL));
        for (DWORD i = 0; i < n; i++) clean = clean && many[i] == 'a';
    }
    CHECK(clean);
    kova_os_close(NULL, file, here);
    CloseHandle(from);
    // An open with a stop is made on a helper, whose own copy of the directory a caller may close.
    if (!dir_new()) return;
    char a[600];
    file_put(in_dir(a, sizeof a, "file"), "x");
    const int32_t top = dir_open(text(dir));
    for (int i = 0; i < 200; i++) {
        struct kova_stop stop = {.until = kova_sys_monotonic() + (uint64_t)i * MS / 100, .due = KOVA_TIMED_OUT};
        const int32_t got = kova_native_os_open_entry(NULL, &stop, top, REF(text("file")), 1, here);
        CHECK(got >= 3 || got == -KOVA_TIMED_OUT);
        if (got >= 3) kova_os_close(NULL, got, here);
    }
    CHECK(rest_is(kova_native_os_open_entry(NULL, (void *)&later, top, REF(text("file")), 1, here), "x"));
    kova_os_close(NULL, top, here);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

// ── Who may do what ─────────────────────────────────────────────────────────────────────────

// What the list of the file or directory at `path` lets a user do that `sid` names, by the entries for it alone; `*own`
// is whether the list is the file's own, not its folder's, and `*rules` how many entries it has.
static ACCESS_MASK rights_of(kova_string path, PSID sid, bool *own, DWORD *rules) {
    uint8_t failure;
    struct kova_path *const p = kova_path_new(path, &failure, here);
    HANDLE h = NULL;
    CHECK(p != NULL && NT_SUCCESS(kova_path_open(&h, p, p->units, (struct kova_opening){.access = READ_CONTROL})));
    free(p);
    const PSECURITY_DESCRIPTOR sd = kova_rules_of(h, here);
    CloseHandle(h);
    ACL *list = NULL;
    BOOL has = FALSE, by_default;
    SECURITY_DESCRIPTOR_CONTROL how = 0;
    DWORD revision;
    CHECK(sd != NULL && GetSecurityDescriptorDacl(sd, &has, &list, &by_default) && has && list != NULL);
    CHECK(GetSecurityDescriptorControl(sd, &how, &revision));
    *own = how & SE_DACL_PROTECTED;
    *rules = list->AceCount;
    ACCESS_MASK may = 0;
    for (DWORD i = 0; i < list->AceCount; i++) {
        void *rule;
        if (GetAce(list, i, &rule) && EqualSid((PSID)&((ACCESS_ALLOWED_ACE *)rule)->SidStart, sid)) may |= ((ACCESS_ALLOWED_ACE *)rule)->Mask;
    }
    free(sd);
    return may;
}

static bool mine_alone(kova_string path) {
    struct kova_user user;
    bool own;
    DWORD rules;
    return rights_of(path, kova_user_sid(&user), &own, &rules) == FILE_ALL_ACCESS && rules == 1;
}

// Makes the directory `path` with one inheritable rule giving `sid` full access.
static void dir_for(kova_string path, PSID sid) {
    struct { _Alignas(8) uint8_t acl[128]; } list;
    SECURITY_DESCRIPTOR sd;
    uint8_t failure;
    HANDLE h = NULL;
    CHECK(dir_made(path) && InitializeAcl((ACL *)list.acl, sizeof list.acl, ACL_REVISION) && InitializeSecurityDescriptor(&sd, SECURITY_DESCRIPTOR_REVISION));
    CHECK(AddAccessAllowedAceEx((ACL *)list.acl, ACL_REVISION, OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE, FILE_ALL_ACCESS, sid));
    CHECK(SetSecurityDescriptorDacl(&sd, TRUE, (ACL *)list.acl, FALSE));
    struct kova_path *const p = kova_path_new(path, &failure, here);
    CHECK(NT_SUCCESS(kova_path_open(&h, p, p->units, (struct kova_opening){.access = WRITE_DAC, .options = FILE_DIRECTORY_FILE})));
    CHECK(kova_rules_set(h, &sd) == 0);
    CloseHandle(h);
    free(p);
}

static void modes_body(void) {
    if (!dir_new()) return;
    CHECK(mine_alone(text(dir)));
    SID everyone = {SID_REVISION, 1, SECURITY_WORLD_SID_AUTHORITY, {SECURITY_WORLD_RID}};
    const ACCESS_MASK read = FILE_READ_DATA | FILE_EXECUTE, write = FILE_WRITE_DATA | FILE_APPEND_DATA | DELETE | WRITE_DAC | WRITE_OWNER | FILE_DELETE_CHILD;
    char a[600], b[600];
    bool own;
    DWORD rules;
    dir_for(in_dir(a, sizeof a, "open"), &everyone);
    const struct { uint32_t mode; ACCESS_MASK may; bool own; } modes[] = {
        {0666, FILE_ALL_ACCESS, false}, {0644, read, true}, {0600, 0, true}, {0640, 0, true}, {0444, read, true}, {0400, 0, true}, {0777, FILE_ALL_ACCESS, false},
    };
    for (size_t i = 0; i < sizeof modes / sizeof *modes; i++) {
        const uint32_t mode = modes[i].mode;
        const kova_string file = in_dir(b, sizeof b, "open/file");
        int32_t fd = kova_native_os_open(NULL, &file, 3, mode, &read_kind, here);
        CHECK(fd >= 3 && kova_native_os_file_write_ref(NULL, &fd, BYTES("x", 1), here) == 0);
        if (fd >= 3) kova_os_close(NULL, fd, here);
        // As it was made, and as `chmod` makes one of another mode, and one of its folder's.
        for (int how = 0; how < 3; how++) {
            if (how != 0) CHECK(kova_native_os_chmod(&file, how == 1 ? 0600 : 0666, here) == 0 && kova_native_os_chmod(&file, mode, here) == 0);
            const ACCESS_MASK may = rights_of(file, &everyone, &own, &rules);
            CHECK(own == modes[i].own && (may & (read | write)) == (modes[i].may & (read | write)));
            CHECK(mode_of(file) == (mode & 0222 ? 0666 : 0444) && file_is(file, "x"));
            if (!(mode & 0044)) CHECK(mine_alone(file));
        }
        CHECK(removed(file) == 0);
        // A directory's own, which what is made in it takes.
        const kova_string made = in_dir(b, sizeof b, "open/dir");
        CHECK(kova_native_os_mkdir(&made, mode, here) == 0);
        CHECK((rights_of(made, &everyone, &own, &rules) & (read | write)) == (modes[i].may & (read | write)) && own == modes[i].own);
        file_put(in_dir(b, sizeof b, "open/dir/in"), "in");
        if (modes[i].may == 0) CHECK(mine_alone(text(b)));
        CHECK((rights_of(text(b), &everyone, &own, &rules) & (read | write)) == (modes[i].may & (read | write)));
        CHECK(kova_native_os_remove_tree(REF(in_dir(b, sizeof b, "open/dir")), here) == 0);
    }
    // Made through a link in a folder of this user's alone, a file is still in the folder it leads to.
    if (links_made(in_dir(a, sizeof a, "link"))) {
        CHECK(link_to("open/linked", a) == 0);
        const int32_t fd = kova_native_os_open(NULL, REF(text(a)), 1, 0644, &read_kind, here);
        CHECK(fd >= 3);
        if (fd >= 3) kova_os_close(NULL, fd, here);
        CHECK((rights_of(in_dir(b, sizeof b, "open/linked"), &everyone, &own, &rules) & (read | write)) == read);
    }
    // A directory closed later closes what is in it, what has a list of its own too, and one opened again opens that.
    CHECK(dir_made(in_dir(b, sizeof b, "open/late/sub")));
    file_put(in_dir(b, sizeof b, "open/late/sub/file"), "x");
    const int32_t listed = kova_native_os_open(NULL, REF(in_dir(b, sizeof b, "open/late/listed")), 1, 0644, &read_kind, here);
    CHECK(listed >= 3);
    if (listed >= 3) kova_os_close(NULL, listed, here);
    static const char *const late[] = {"open/late", "open/late/sub", "open/late/sub/file", "open/late/listed"};
    const struct { uint32_t mode; ACCESS_MASK may; } then[] = {{0700, 0}, {0755, read}, {0777, read | write}, {0750, 0}};
    for (size_t i = 0; i < sizeof then / sizeof *then; i++) {
        CHECK(kova_native_os_chmod(REF(in_dir(b, sizeof b, late[0])), then[i].mode, here) == 0);
        for (size_t k = 0; k < sizeof late / sizeof *late; k++)
            CHECK((rights_of(in_dir(b, sizeof b, late[k]), &everyone, &own, &rules) & (read | write)) == then[i].may);
    }
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_modes(void) {
    no_handle_left(modes_body);
}

// ── Drafts ──────────────────────────────────────────────────────────────────────────────────
struct draft {
    int32_t fd, dir;
    kova_string name, temp;
};

static struct draft draft_new(kova_string path, bool private_file, uint32_t mode, const char *content) {
    struct draft d = {.name = KOVA_STRING("", 0), .temp = KOVA_STRING("", 0)};
    d.fd = kova_native_os_draft_open(&path, private_file, mode, &d.dir, &d.name, &d.temp, here);
    if (d.fd >= 3) CHECK(kova_native_os_file_write_ref(NULL, &d.fd, BYTES(content, strlen(content)), here) == 0);
    return d;
}

static uint8_t draft_finish(struct draft *d, bool private_file, uint32_t mode) {
    return kova_native_os_draft_finish(d->fd, d->dir, &d->name, private_file, mode, &d->temp, here);
}

static void draft_drop(struct draft *d) {
    if (d->fd >= 3) kova_native_os_draft_drop(NULL, d->fd, d->dir, &d->temp, here);
    kova_drop_string(&d->name);
    kova_drop_string(&d->temp);
}

static void draft_left(const char *path) {
    struct draft d = draft_new(text(path), false, 0666, "half");
    fprintf(stderr, "%d", d.fd >= 3 && d.temp.len != 0);
    TerminateProcess(GetCurrentProcess(), 7);
}

static void drafts_body(void) {
    if (!dir_new()) return;
    SID everyone = {SID_REVISION, 1, SECURITY_WORLD_SID_AUTHORITY, {SECURITY_WORLD_RID}};
    char a[600], b[600], hidden[700];
    bool own;
    DWORD rules;
    const kova_string folder = in_dir(a, sizeof a, "open"), file = in_dir(b, sizeof b, "open/file");
    dir_for(folder, &everyone);
    // A new file: this user's alone while it is written, and then of its folder's rules.
    struct draft d = draft_new(file, false, 0666, "first");
    CHECK(d.fd >= 3 && kind_of(file, true) == 105 && names_in(folder, (const char *)d.temp.ptr, 1) == 1);
    snprintf(hidden, sizeof hidden, "%s/%s", a, (const char *)d.temp.ptr);
    CHECK(mine_alone(text(hidden)) && (GetFileAttributesA(hidden) & FILE_ATTRIBUTE_HIDDEN));
    CHECK(draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    CHECK(file_is(file, "first") && names_in(folder, "file", 1) == 1 && !(GetFileAttributesA(b) & FILE_ATTRIBUTE_HIDDEN));
    CHECK(rights_of(file, &everyone, &own, &rules) == FILE_ALL_ACCESS && !own);
    // Over one that a reader has, who still reads the old.
    int32_t reader = file_open(file, 0);
    d = draft_new(file, false, 0666, "second");
    CHECK(file_is(file, "first") && draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    CHECK(file_is(file, "second") && rest_is(reader, "first"));
    // Dropped, and with its program gone: nothing is left.
    d = draft_new(file, false, 0666, "third");
    draft_drop(&d);
    char got[64];
    CHECK(in_child_code(draft_left, b, got, sizeof got) == 7 && strcmp(got, "1") == 0);
    CHECK(file_is(file, "second") && names_in(folder, "file", 1) == 1);
    // Refused where a program doesn't share the old one, which stays.
    HANDLE h = theirs(b, GENERIC_READ, FILE_SHARE_READ);
    d = draft_new(file, false, 0666, "third");
    CHECK(draft_finish(&d, false, 0666) == 6);
    draft_drop(&d);
    CloseHandle(h);
    CHECK(file_is(file, "second") && names_in(folder, "file", 1) == 1);
    // It takes the old one's rules and attributes, whatever its own mode; a private one never does.
    CHECK(kova_native_os_chmod(&file, 0400, here) == 0);
    d = draft_new(file, false, 0666, "third");
    CHECK(draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    CHECK(file_is(file, "third") && mine_alone(file) && mode_of(file) == 0444);
    CHECK(kova_native_os_chmod(&file, 0666, here) == 0 && !mine_alone(file));
    d = draft_new(file, true, 0600, "secret");
    CHECK(draft_finish(&d, true, 0600) == 0);
    draft_drop(&d);
    CHECK(file_is(file, "secret") && mine_alone(file));
    // A new one's mode; no draft of a directory; and one below a file or nothing.
    CHECK(removed(file) == 0);
    d = draft_new(file, false, 0444, "read");
    CHECK(draft_finish(&d, false, 0444) == 0);
    draft_drop(&d);
    CHECK((rights_of(file, &everyone, &own, &rules) & (FILE_READ_DATA | FILE_WRITE_DATA)) == FILE_READ_DATA && mode_of(file) == 0444);
    const struct { const char *path; int32_t fd; } none[] = {{"open", -8}, {"open/", -8}, {"open/file/x", -9}, {"no/file", -5}, {"open/file/", -9}};
    for (size_t i = 0; i < sizeof none / sizeof *none; i++) {
        d = draft_new(in_dir(hidden, sizeof hidden, none[i].path), false, 0666, "");
        CHECK(d.fd == none[i].fd);
        draft_drop(&d);
    }
    d = draft_new(text("//./NUL"), false, 0666, "");
    CHECK(d.fd == -4);
    draft_drop(&d);
    // An ordinary one goes through a link, a private one takes its place.
    if (links_made(in_dir(hidden, sizeof hidden, "link"))) {
        CHECK(link_to("open/made", hidden) == 0);
        d = draft_new(text(hidden), false, 0666, "through");
        CHECK(d.fd >= 3 && draft_finish(&d, false, 0666) == 0);
        draft_drop(&d);
        CHECK(kind_of(text(hidden), false) == 3 && file_is(in_dir(b, sizeof b, "open/made"), "through"));
        d = draft_new(text(hidden), true, 0600, "secret");
        CHECK(d.fd >= 3 && draft_finish(&d, true, 0600) == 0);
        draft_drop(&d);
        CHECK(kind_of(text(hidden), false) == 1 && file_is(text(hidden), "secret") && file_is(text(b), "through"));
    }
    // OWNER RIGHTS stays a rule for the owner, not a grant to the user who made the file.
    SID owner = {SID_REVISION, 1, SECURITY_CREATOR_SID_AUTHORITY, {SECURITY_CREATOR_OWNER_RIGHTS_RID}};
    dir_for(in_dir(a, sizeof a, "owner"), &owner);
    const kova_string inherited = in_dir(b, sizeof b, "owner/file");
    d = draft_new(inherited, false, 0666, "first");
    CHECK(d.fd >= 3 && draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    CHECK(file_is(inherited, "first") && rights_of(inherited, &owner, &own, &rules) == FILE_ALL_ACCESS && !own && rules == 1);
    const kova_string secret = in_dir(hidden, sizeof hidden, "owner/private");
    d = draft_new(secret, true, 0600, "secret");
    CHECK(d.fd >= 3 && draft_finish(&d, true, 0600) == 0);
    draft_drop(&d);
    struct kova_user user;
    CHECK(file_is(secret, "secret") && rights_of(secret, kova_user_sid(&user), &own, &rules) == FILE_ALL_ACCESS && own && rules == 1);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_drafts(void) {
    no_handle_left(drafts_body);
}

// ── Locks ───────────────────────────────────────────────────────────────────────────────────
static void lock_holder(const char *path) {
    int32_t fd = -1;
    const uint8_t failure = kova_native_os_file_lock(NULL, NULL, REF(text(path)), 0666, &fd, here);
    fprintf(stderr, "%d", failure);
    fflush(stderr);
    Sleep(INFINITE);
}

static uint8_t lock_within(kova_string path, unsigned ms, int32_t *fd) {
    struct kova_stop stop = {.until = kova_sys_monotonic() + ms * MS, .due = KOVA_TIMED_OUT};
    return kova_native_os_file_lock(NULL, &stop, &path, 0666, fd, here);
}

static void *lock_waiter(void *path) {
    int32_t fd = -1;
    CHECK(lock_within(text(path), 20000, &fd) == 0);
    if (fd >= 3) kova_os_file_unlock(NULL, fd, here);
    return NULL;
}

static void test_file_locks(void) {
    if (!dir_new()) return;
    char a[600];
    const kova_string file = in_dir(a, sizeof a, "lock");
    // Held by another process: a wait for it ends in time, its content can still be read and written, and its end lets go.
    HANDLE from, to;
    CHECK(CreatePipe(&from, &to, NULL, 0));
    inherited(to);
    const HANDLE process = child_start("child", (uintptr_t)lock_holder - (uintptr_t)GetModuleHandleW(NULL), a, NULL, to);
    CloseHandle(to);
    char said = 0;
    CHECK(pipe_read((int)(intptr_t)from, &said, 1) == 1 && said == '0');
    int32_t fd = -1;
    CHECK(lock_within(file, 0, &fd) == KOVA_TIMED_OUT);
    const uint64_t began = kova_sys_monotonic();
    CHECK(lock_within(file, 100, &fd) == KOVA_TIMED_OUT && kova_sys_monotonic() - began >= 90 * MS);
    file_put(file, "content");
    CHECK(file_is(file, "content"));
    pthread_t id[3];
    for (int i = 0; i < 3; i++) CHECK(pthread_create(&id[i], NULL, lock_waiter, a) == 0);
    pause_ms(50);
    TerminateProcess(process, 0);
    CHECK(child_end(process) == 0);
    CloseHandle(from);
    for (int i = 0; i < 3; i++) CHECK(pthread_join(id[i], NULL) == 0);
    CHECK(lock_within(file, 5000, &fd) == 0 && file_is(file, "content"));
    kova_os_file_unlock(NULL, fd, here);
    // Two readers at once, by an open directory; no writer beside them. Not what isn't there.
    const int32_t top = dir_open(text(dir));
    int32_t one = -1, two = -1, three = -1;
    CHECK(kova_native_os_lock_entry(NULL, NULL, top, REF(text("lock")), true, false, &one, here) == 0);
    CHECK(kova_native_os_lock_entry(NULL, NULL, top, REF(text("lock")), true, false, &two, here) == 0);
    struct kova_stop over = {.until = 0, .due = KOVA_TIMED_OUT};
    CHECK(kova_native_os_lock_entry(NULL, &over, top, REF(text("lock")), false, false, &three, here) == KOVA_TIMED_OUT);
    kova_os_file_unlock(NULL, one, here);
    kova_os_file_unlock(NULL, two, here);
    CHECK(kova_native_os_lock_entry(NULL, &over, top, REF(text("lock")), false, false, &three, here) == 0);
    kova_os_file_unlock(NULL, three, here);
    CHECK(kova_native_os_lock_entry(NULL, NULL, top, REF(text("new")), false, false, &one, here) == 5);
    CHECK(kova_native_os_lock_entry(NULL, NULL, top, REF(text("new")), false, true, &one, here) == 0);
    kova_os_file_unlock(NULL, one, here);
    // A directory's, by either name: two readers and no writer. It holds up neither the directory's move nor its removal.
    char b[600], c[600];
    const kova_string inner = in_dir(b, sizeof b, "inner"), moved = in_dir(c, sizeof c, "moved");
    CHECK(kova_native_os_mkdir(REF(inner), 0777, here) == 0);
    const int32_t in = dir_open(inner);
    CHECK(kova_native_os_lock_entry(NULL, NULL, in, REF(text(".")), true, false, &one, here) == 0);
    CHECK(kova_native_os_lock_entry(NULL, &over, top, REF(text("inner")), true, false, &two, here) == 0);
    CHECK(kova_native_os_lock_entry(NULL, &over, top, REF(text("inner")), false, false, &three, here) == KOVA_TIMED_OUT);
    kova_os_file_unlock(NULL, one, here);
    kova_os_file_unlock(NULL, two, here);
    CHECK(kova_native_os_lock_entry(NULL, &over, top, REF(text("inner")), false, false, &three, here) == 0);
    CHECK(kova_native_os_rename(REF(inner), REF(moved), here) == 0);
    CHECK(kova_native_os_remove_tree(REF(moved), here) == 0);
    kova_os_file_unlock(NULL, three, here);
    kova_os_close(NULL, in, here);
    kova_os_close(NULL, top, here);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

// ── A test's data ───────────────────────────────────────────────────────────────────────────
// Copied into a simulated world, whose nodes move as there are more of them.
static void testdata_body(void) {
    if (!dir_new()) return;
    char a[600], name[64];
    CHECK(dir_made(in_dir(a, sizeof a, "data/sub")) && dir_made(in_dir(a, sizeof a, "out")));
    file_put(in_dir(a, sizeof a, "data/sub/file"), "kept");
    for (int i = 0; i < 20; i++) {
        snprintf(name, sizeof name, "data/%d", i);
        junction_new(in_dir(a, sizeof a, name), in_dir(a + 300, sizeof a - 300, "out"));
    }
    struct kova_world *const w = kova_os_sim_new(7, here);
    in_dir(a, sizeof a, "none");
    CHECK(kova_testdata_load(w, a, here) == 0);
    const size_t before = w->node_count;
    in_dir(a, sizeof a, "data");
    CHECK(kova_testdata_load(w, a, here) == 0 && w->node_count == before + 23);
    int links = 0;
    for (size_t i = before; i < w->node_count; i++) {
        const struct kova_sim_node *const node = &w->nodes[i];
        const size_t len = node->target.f_count;
        links += node->kind == 3 && len > 4 && memcmp((const char *)node->target.f_items + len - 4, "/out", 4) == 0;
        CHECK(node->fixture && (node->kind != 1 || node->file.size == 4));
    }
    CHECK(links == 20);
    kova_os_sim_drop(w, here);
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_testdata(void) {
    no_handle_left(testdata_body);
}

// A link's `..` goes from where Windows says, for a draft as for an open: from the link's place on the path behind a junction,
// and from its place on the disk behind a link. One to nothing never makes a file at the wrong one of the two.
static void links_behind_body(void) {
    if (!dir_new()) return;
    char a[600], b[600], c[600];
    CHECK(dir_made(in_dir(a, sizeof a, "far/deep")) && dir_made(in_dir(a, sizeof a, "far/sub")) && dir_made(in_dir(b, sizeof b, "near/sub")));
    if (links_made(in_dir(c, sizeof c, "far/deep/link"))) {
        CHECK(link_to("../file", c) == 0);
        in_dir(c, sizeof c, "far/deep/new");
        CHECK(link_to("../sub/new", c) == 0);
        in_dir(c, sizeof c, "far/deep/dir");
        CHECK(link_to("../sub", c) == 0);
        in_dir(c, sizeof c, "near/behind");
        CHECK(link_to("../far/deep", c) == 0);
        junction_new(in_dir(c, sizeof c, "near/junction"), in_dir(a, sizeof a, "far/deep"));
        static const char *const ways[] = {"near/behind", "near/junction"};
        for (int i = 0; i < 2; i++) {
            char name[64];
            if (i == 1 && !junction_followed(text(c))) break;
            file_put(in_dir(a, sizeof a, "far/file"), "far");
            file_put(in_dir(a, sizeof a, "near/file"), "near");
            snprintf(name, sizeof name, "%s/link", ways[i]);
            CHECK(file_is(in_dir(a, sizeof a, name), i == 0 ? "far" : "near"));
            struct draft d = draft_new(text(a), false, 0666, "drafted");
            CHECK(draft_finish(&d, false, 0666) == 0);
            draft_drop(&d);
            CHECK(file_is(text(a), "drafted") && file_is(in_dir(b, sizeof b, i == 0 ? "near/file" : "far/file"), i == 0 ? "near" : "far"));
            snprintf(name, sizeof name, "%s/new", ways[i]);
            d = draft_new(in_dir(a, sizeof a, name), false, 0666, "");
            CHECK(d.fd == -5);
            draft_drop(&d);
            const int32_t fd = kova_native_os_open(NULL, REF(text(a)), 1, 0644, &read_kind, here);
            CHECK(fd >= 3);
            if (fd >= 3) kova_os_close(NULL, fd, here);
            CHECK(removed(in_dir(b, sizeof b, i == 0 ? "far/sub/new" : "near/sub/new")) == 0 && names_in(in_dir(b, sizeof b, "far/sub"), NULL, 0) + names_in(in_dir(b, sizeof b, "near/sub"), NULL, 0) == 0);
        }
        // Where the two are one, a link to nothing is followed: it makes its target.
        struct draft d = draft_new(in_dir(a, sizeof a, "far/deep/new"), false, 0666, "drafted");
        CHECK(draft_finish(&d, false, 0666) == 0 && file_is(in_dir(a, sizeof a, "far/sub/new"), "drafted"));
        draft_drop(&d);
    }
    CHECK(kova_native_os_remove_tree(REF(text(dir)), here) == 0);
}

static void test_file_links_behind(void) {
    no_handle_left(links_behind_body);
}

// ── The environment ─────────────────────────────────────────────────────────────────────────
static void test_file_environment(void) {
    kova_string got = KOVA_STRING("", 0);
    CHECK(SetEnvironmentVariableW(L"Kova_t\u00e4st", L"\U0001f600 = \xd800") && SetEnvironmentVariableW(L"KOVA_EMPTY", L""));
    const char *const value = "\xf0\x9f\x98\x80 = \xed\xa0\x80";
    CHECK(kova_native_os_has_env(REF(text("KOVA_T\xc3\xa4ST")), here) && !kova_native_os_has_env(REF(text("KOVA_NONE")), here));
    CHECK(kova_native_os_has_env(REF(text("KOVA_EMPTY")), here));
    CHECK(!kova_native_os_has_env(REF(text("")), here) && !kova_native_os_has_env(REF(text("=C:")), here));
    kova_native_os_env_into(&got, REF(text("Kova_t\xc3\xa4st")), here);
    CHECK(same(got, value));
    kova_drop_string(&got);
    int found = 0, r;
    kova_string name, held;
    for (size_t i = 0; (r = kova_os_env_at(NULL, i, &name, &held, here)) != 2; i++) {
        if (r != 0) continue;
        found += same(name, "Kova_t\xc3\xa4st") && same(held, value);
        CHECK(memchr(name.ptr, '=', name.len) == NULL);
    }
    CHECK(found == 1);
}

// ── A disk of another kind ──────────────────────────────────────────────────────────────────
// `KOVA_TEST_DISK` names an empty directory on one with FAT or exFAT: no links, no rules of who may do what, and no
// name replaced or removed while the file is open.
static void test_file_plain_disk(void) {
    kova_string disk = KOVA_STRING("", 0);
    kova_native_os_env_into(&disk, REF(text("KOVA_TEST_DISK")), here);
    CHECK(disk.len < sizeof dir);
    snprintf(dir, sizeof dir, "%.*s", (int)disk.len, (const char *)disk.ptr);
    kova_drop_string(&disk);
    if (dir[0] == 0) return;
    char a[600], b[600], c[600];
    CHECK(dir_made(in_dir(a, sizeof a, "tree/sub")) && dir_made(in_dir(a, sizeof a, "two")));
    const kova_string file = in_dir(a, sizeof a, "file"), other = in_dir(b, sizeof b, "other");
    file_put(file, "old");
    file_put(other, "new");
    int32_t reader = file_open(file, 0);
    CHECK(kova_native_os_rename(&other, &file, here) == 6 && file_is(file, "old"));
    CHECK(rest_is(reader, "old"));
    CHECK(kova_native_os_rename(&other, &file, here) == 0 && file_is(file, "new"));
    // Read-only: replaced and removed nonetheless, or refused, but never half done.
    CHECK(kova_native_os_chmod(&file, 0444, here) == 0 && mode_of(file) == 0444);
    CHECK(removed(file) == 0 && kind_of(file, true) == 105);
    // Nothing is private there, so what must be fails.
    CHECK(kova_native_os_open(NULL, &file, 3, 0600, &read_kind, here) == -4 && kind_of(file, true) == 105);
    struct draft d = draft_new(file, true, 0600, "");
    CHECK(d.fd == -4);
    draft_drop(&d);
    d = draft_new(file, false, 0666, "drafted");
    CHECK(d.fd >= 3 && draft_finish(&d, false, 0600) == 4 && kind_of(file, true) == 105);
    draft_drop(&d);
    d = draft_new(file, false, 0666, "drafted");
    CHECK(d.fd >= 3 && draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    d = draft_new(file, false, 0666, "again");
    CHECK(d.fd >= 3 && draft_finish(&d, false, 0666) == 0);
    draft_drop(&d);
    CHECK(file_is(file, "again") && names_in(text(dir), "file", 1) == 3);
    d = draft_new(file, false, 0666, "dropped");
    draft_drop(&d);
    CHECK(names_in(text(dir), "file", 1) == 3);
    CHECK(kova_native_os_symlink(REF(text("file")), REF(in_dir(c, sizeof c, "link")), here) != 0);
    const int32_t top = dir_open(text(dir)), two = dir_open(in_dir(c, sizeof c, "two"));
    CHECK(kova_native_os_link_entry(top, REF(text("file")), two, REF(text("file")), here) == 4);
    CHECK(kova_native_os_move_entry(top, REF(text("file")), two, REF(text("file")), false, here) == 0);
    CHECK(kova_native_os_move_entry(two, REF(text("file")), top, REF(text("file")), true, here) == 0);
    kova_string made = {0};
    CHECK(kova_os_mkdtemp(&made, here) == 0);
    const int32_t away = dir_open(made);
    CHECK(kova_native_os_move_entry(top, REF(text("file")), away, REF(text("file")), false, here) == KOVA_CROSS_DEVICE);
    kova_os_close(NULL, away, here);
    CHECK(kova_native_os_remove_tree(&made, here) == 0);
    kova_drop_string(&made);
    int32_t lock = -1, second = -1;
    CHECK(lock_within(file, 100, &lock) == 0 && lock_within(file, 100, &second) == KOVA_TIMED_OUT);
    kova_os_file_unlock(NULL, lock, here);
    CHECK(kova_native_os_sync_dir(REF(text(dir)), here) == 0);
    kova_os_close(NULL, top, here);
    kova_os_close(NULL, two, here);
    file_put(in_dir(c, sizeof c, "tree/sub/file"), "x");
    CHECK(kova_native_os_remove_tree(REF(in_dir(c, sizeof c, "tree")), here) == 0 && removed(file) == 0);
    CHECK(removed(in_dir(c, sizeof c, "two")) == 0 && names_in(text(dir), NULL, 0) == 0);
}

#define FILE_TESTS TEST(file_names), TEST(file_long_paths), TEST(file_links), TEST(file_links_behind), TEST(file_dir_held), TEST(file_tree_swapped), TEST(file_open_elsewhere), TEST(file_entries), TEST(file_bytes), TEST(file_read_stopped), TEST(file_modes), TEST(file_drafts), TEST(file_locks), TEST(file_testdata), TEST(file_environment), TEST(file_plain_disk),
