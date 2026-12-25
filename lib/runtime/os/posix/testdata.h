// Copies test fixtures before user code starts. No host path or descriptor is kept in the world.
#include <limits.h>
static int kova_testdata_open(int dir, const char *name, int flags) {
    int fd;
    do fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | flags);
    while (fd < 0 && errno == EINTR);
    return fd;
}

static int kova_testdata_file(int fd, struct kova_sim_file *file, const char *at) {
    struct stat st;
    if (fstat(fd, &st) != 0) return errno;
    // The entry may have changed type since listing. Never read a device or wait on a pipe.
    if (!S_ISREG(st.st_mode)) return EINVAL;
    uint8_t buf[8192];
    for (;;) {
        const ssize_t n = read(fd, buf, sizeof buf);
        if (n == 0) return 0;
        if (n > 0) kova_sim_file_put(file, file->size, buf, (size_t)n, at);
        else if (errno != EINTR) return errno;
    }
}

static size_t kova_testdata_node(struct kova_world *w, size_t parent, kova_string name, uint8_t kind, const char *at) {
    const size_t node = kova_sim_node_new(w, kind, kind == 3 ? 0777 : kind == 2 ? 0555 : 0444, parent, at);
    w->nodes[node].fixture = true;
    kova_sim_link(w, parent, name, node, at);
    return node;
}

static int kova_testdata_link(struct kova_world *w, int fd, const char *path, size_t parent, kova_string name, const char *at) {
    char target[PATH_MAX];
    ssize_t n;
    do n = readlinkat(fd, path, target, sizeof target);
    while (n < 0 && errno == EINTR);
    if (n < 0) return errno;
    if ((size_t)n == sizeof target) return ENAMETOOLONG;
    const size_t node = kova_testdata_node(w, parent, name, 3, at);
    kova_put(&w->nodes[node].target, target, (size_t)n);
    return 0;
}

// Owns fd. Insert in name order, so no entry already copied needs to move.
static int kova_testdata_dir(struct kova_world *w, int fd, size_t parent, const char *at) {
    DIR *dir = fdopendir(fd);
    if (dir == NULL) {
        const int err = errno;
        close(fd);
        return err;
    }
    struct kova_dir_name *names = NULL;
    size_t count = 0;
    int err = kova_dir_names(dir, &names, &count, true, at);
    if (count > 1) qsort(names, count, sizeof *names, kova_dir_name_order);
    for (size_t i = 0; err == 0 && i < count; ++i) {
        const struct kova_dir_name *entry = &names[i];
        const char *name = (const char *)entry->name.ptr;
        if (entry->kind == 3) {
            err = kova_testdata_link(w, fd, name, parent, entry->name, at);
            continue;
        }
        if (entry->kind != 1 && entry->kind != 2) continue;
        const bool directory = entry->kind == 2;
        const int child = kova_testdata_open(fd, name, directory ? O_DIRECTORY : O_NONBLOCK);
        if (child < 0) {
            err = errno;
            break;
        }
        const size_t node = kova_testdata_node(w, parent, entry->name, entry->kind, at);
        if (directory) err = kova_testdata_dir(w, child, node, at);
        else {
            err = kova_testdata_file(child, &w->nodes[node].file, at);
            close(child);
        }
    }
    for (size_t i = 0; i < count; ++i) kova_drop_string(&names[i].name);
    free(names);
    closedir(dir);
    return err;
}

static int kova_testdata_copy(struct kova_world *w, const char *path, const char *at) {
    const kova_string name = KOVA_STRING("testdata", 8);
    const int fd = kova_testdata_open(AT_FDCWD, path, O_DIRECTORY);
    if (fd < 0) {
        const int err = errno;
        if (err == ENOENT) return 0;
        if (err != ENOTDIR && err != ELOOP) return err;
        // Linux reports ENOTDIR for O_DIRECTORY | O_NOFOLLOW on a link.
        struct stat st;
        if (fstatat(AT_FDCWD, path, &st, AT_SYMLINK_NOFOLLOW) != 0) return errno;
        if (S_ISLNK(st.st_mode)) return kova_testdata_link(w, AT_FDCWD, path, w->root.cwd, name, at);
        return S_ISDIR(st.st_mode) ? err : 0;
    }
    const size_t node = kova_testdata_node(w, w->root.cwd, name, 2, at);
    return kova_testdata_dir(w, fd, node, at);
}

KOVA_SYS uint8_t kova_testdata_load(struct kova_world *w, const char *path, const char *at) {
    const int err = path == NULL ? 0 : kova_testdata_copy(w, path, at);
    return err == 0 ? 0 : kova_os_failure(err);
}
