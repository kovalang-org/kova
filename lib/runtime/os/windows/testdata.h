// Copies test fixtures before user code starts. No host path or handle is kept in the world.

static size_t kova_testdata_node(struct kova_world *w, size_t parent, kova_string name, uint8_t kind, const char *at) {
    const size_t node = kova_sim_node_new(w, kind, kind == 3 ? 0777 : kind == 2 ? 0555 : 0444, parent, at);
    w->nodes[node].fixture = true;
    kova_sim_link(w, parent, name, node, at);
    return node;
}

// What is at a name of the open directory `in`, or at a path where that is NULL: opened as itself, and copied as what that
// handle says it is.
static uint8_t kova_testdata_copy(struct kova_world *w, HANDLE in, const struct kova_path *p, size_t parent, kova_string name, const char *at) {
    HANDLE h;
    const NTSTATUS s = kova_nt_open(&h, NULL, (struct kova_opening){
        .in = in, .at = p->at, .units = p->units, .links = KOVA_LINK_ITSELF, .access = FILE_READ_DATA, .overlapped = true});
    if (!NT_SUCCESS(s)) return in == NULL && s == KOVA_STATUS_NAME_NOT_FOUND ? 0 : kova_status_failure(s);
    struct kova_facts f;
    uint8_t failure = kova_facts(h, &f);
    const int32_t fd = kova_file_new(h);
    // At the top only a directory or a link is a test's data.
    if (failure == 0 && f.kind == 3) {
        kova_string target = KOVA_STRING("", 0);
        failure = kova_link_target(h, &target, at);
        if (failure == 0) {
            const size_t node = kova_testdata_node(w, parent, name, 3, at); // first: it may move the nodes
            kova_put(&w->nodes[node].target, target.ptr, target.len);
        }
        kova_drop_string(&target);
    } else if (failure == 0 && f.kind == 1 && in != NULL) {
        const size_t node = kova_testdata_node(w, parent, name, 1, at);
        struct kova_sim_file *const file = &w->nodes[node].file;
        uint8_t buf[8192];
        for (int64_t n; failure == 0 && (n = kova_real_file_read(NULL, fd, true, buf, sizeof buf, at)) != 0;) {
            if (n < 0) failure = (uint8_t)-n;
            else kova_sim_file_put(file, file->size, buf, (size_t)n, at);
        }
    } else if (failure == 0 && f.kind == 2) {
        const size_t node = kova_testdata_node(w, parent, name, 2, at);
        HANDLE list;
        struct kova_dir_name *names = NULL;
        size_t count = 0;
        failure = kova_open_again(&list, h, FILE_LIST_DIRECTORY | FILE_TRAVERSE);
        if (failure == 0) {
            failure = kova_dir_names(list, &names, &count, at);
            for (size_t i = 0; failure == 0 && i < count; i++) {
                struct kova_path *const entry = kova_entry_new(names[i].name, at);
                failure = entry == NULL ? 4 : kova_testdata_copy(w, list, entry, node, names[i].name, at);
                free(entry);
            }
            kova_dir_names_free(names, count);
            CloseHandle(list);
        }
    }
    CloseHandle(h);
    return failure;
}

KOVA_SYS uint8_t kova_testdata_load(struct kova_world *w, const char *path, const char *at) {
    if (path == NULL || *path == 0) return 0;
    uint8_t failure = 0;
    struct kova_path *const p = kova_path_new(KOVA_STRING(path, strlen(path)), &failure, at);
    if (p == NULL) return failure;
    failure = kova_testdata_copy(w, NULL, p, w->root.cwd, KOVA_STRING("testdata", 8), at);
    free(p);
    return failure;
}
