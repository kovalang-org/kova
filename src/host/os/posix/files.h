// ---- files ----

int32_t kovac_host_output_mode(int32_t file, int32_t dir) {
    struct stat st;
    if (fstat(file, &st) || faccessat(dir, ".", W_OK | X_OK, 0)) return -errno;
#ifdef KOVA_HOST_QUARANTINE
    // Even an unchanged signed file can now require approval to launch.
    if (fgetxattr(file, KOVA_HOST_QUARANTINE, NULL, 0, 0, 0) >= 0 || errno != ENOATTR) return -EPERM;
#endif
    return st.st_mode & 07777;
}

static atomic_flag kovac_host_batch_active = ATOMIC_FLAG_INIT;

int32_t kovac_host_batch_enter(const uint8_t *path, size_t path_len) {
    if (path_len == 0) return -ENOENT;
    if (memchr(path, 0, path_len) != NULL) return -EINVAL;
    char *name = strndup((const char *)path, path_len);
    if (name == NULL) return -ENOMEM;
    if (atomic_flag_test_and_set(&kovac_host_batch_active)) {
        free(name);
        return -EBUSY;
    }
    int fd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int err = 0;
    if (fd < 0) {
        err = errno;
    } else if (chdir(name) != 0) {
        err = errno;
        close(fd);
    }
    free(name);
    if (err == 0) return fd;
    atomic_flag_clear(&kovac_host_batch_active);
    return -err;
}

int32_t kovac_host_batch_restore(int32_t saved) {
    const int err = fchdir(saved) == 0 ? 0 : errno;
    close(saved);
    if (err == 0) atomic_flag_clear(&kovac_host_batch_active);
    return err;
}

int64_t kovac_host_read_at(int32_t fd, uint8_t *out, size_t out_len, uint64_t offset) {
    size_t done = 0;
    while (done < out_len) {
        const ssize_t n = pread(fd, out + done, out_len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (n == 0) break;
        done += (size_t)n;
    }
    return (int64_t)done;
}

int32_t kovac_host_write_at(int32_t fd, const uint8_t *data, size_t data_len, uint64_t offset) {
    size_t done = 0;
    while (done < data_len) {
        const ssize_t n = pwrite(fd, data + done, data_len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        done += (size_t)n;
    }
    return 0;
}

bool kovac_host_executable(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return false;
    const bool ok = access(z, X_OK) == 0;
    free(z);
    return ok;
}

int32_t kovac_host_open_dir(int32_t parent, const char *name) {
    const int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
    int fd = parent < 0 ? open(name, flags) : openat(parent, name, flags | O_NOFOLLOW);
    return fd < 0 ? -errno : fd;
}

int32_t kovac_host_mkdir_at(int32_t dir, const char *name, uint32_t mode) {
    return mkdirat(dir, name, (mode_t)mode) == 0 ? 0 : errno;
}

int32_t kovac_host_dir_lock(int32_t dir) {
    const int32_t fd = kovac_host_open_dir(dir, ".");
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    const int err = errno;
    close(fd);
    return err == EWOULDBLOCK || err == EINTR ? -EAGAIN : -err;
}

bool kovac_host_same_file(int32_t fd, const char *path) {
    struct stat opened, named;
    return fstat(fd, &opened) == 0 && stat(path, &named) == 0 &&
           opened.st_dev == named.st_dev && opened.st_ino == named.st_ino;
}

bool kovac_host_is_dir_at(int32_t fd, const char *name) {
    struct stat st;
    return fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(st.st_mode);
}

int32_t kovac_host_unlink_at(int32_t fd, const char *name, bool dir) {
    return unlinkat(fd, name, dir ? AT_REMOVEDIR : 0) == 0 ? 0 : errno;
}

// Empty a private staging tree using only opened directories. Never descend into a link.
void kovac_host_clear_dir(int32_t fd) {
    int scan = kovac_host_open_dir(fd, ".");
    if (scan < 0) return;
    DIR *dir = fdopendir(scan);
    if (dir == NULL) {
        close(scan);
        return;
    }
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        const char *name = entry->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        if (unlinkat(fd, name, 0) == 0) continue;
        int child = kovac_host_open_dir(fd, name);
        if (child < 0) continue;
        kovac_host_clear_dir(child);
        close(child);
        unlinkat(fd, name, AT_REMOVEDIR);
    }
    closedir(dir);
}

int32_t kovac_host_open_rewrite(int32_t dir, const char *source, const char *staged) {
    if (dir < 0) dir = AT_FDCWD;
    struct stat st;
    if (fstatat(dir, source, &st, AT_SYMLINK_NOFOLLOW) != 0) return -errno;
    if (S_ISLNK(st.st_mode)) return -ELOOP;
    const mode_t mode = st.st_mode & 07777;
    int fd;
    do fd = openat(dir, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) return -errno;
    if (fchmod(fd, mode) == 0) return fd;
    const int err = errno;
    close(fd);
    unlinkat(dir, staged, 0);
    return -err;
}

int32_t kovac_host_sync_file(int32_t fd) {
    int result;
    do result = fsync(fd);
    while (result != 0 && errno == EINTR);
    return result == 0 ? 0 : errno;
}

// What closing the file would report, such as a full quota on a network file system.
int32_t kovac_host_settle_file(int32_t fd) {
    const int copy = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (copy < 0) return errno;
    return close(copy) == 0 || errno == EINTR ? 0 : errno;
}

int32_t kovac_host_open_product(int32_t dir, const char *name, uint32_t *mode) {
    int fd;
    do fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) return -errno;
    struct stat st;
    const int err = fstat(fd, &st) < 0 ? errno : !S_ISREG(st.st_mode) ? EINVAL : 0;
    if (err == 0) {
        *mode = st.st_mode & 07777;
        return fd;
    }
    close(fd);
    return -err;
}

int32_t kovac_host_create_product(int32_t dir, const char *name, uint32_t mode) {
    int fd;
    do fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
    while (fd < 0 && errno == EINTR);
    return fd < 0 ? -errno : fd;
}

int32_t kovac_host_set_file_mode(int32_t fd, uint32_t mode) {
    return fchmod(fd, mode) == 0 ? 0 : errno;
}

int32_t kovac_host_open_read(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return -ENOMEM;
    int fd;
    do fd = open(z, O_RDONLY | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    const int err = errno;
    free(z);
    return fd < 0 ? -err : fd;
}

// Machine stamps are meaningful only within one boot. Sample the boot-relative
// clock too so a wall clock step can invalidate earlier observations.
bool kovac_host_boot(uint8_t *id, size_t len, int64_t *times, size_t count) {
    if (len != 37 || count != 2) return false;
    if (!kovac_host_boot_id(id, len)) return false;
    struct timespec wall, up;
    if (clock_gettime(CLOCK_REALTIME, &wall) || clock_gettime(KOVA_HOST_SINCE_BOOT, &up)) return false;
    times[0] = wall.tv_sec * 1000000000LL + wall.tv_nsec;
    times[1] = up.tv_sec * 1000000000LL + up.tv_nsec;
    return true;
}

static bool local_file(int32_t fd) {
    struct statfs fs;
    return !fstatfs(fd, &fs) && local_volume(&fs);
}

// A path can switch volumes between lstat and statfs. Take both observations
// from one descriptor, without following a final link or reading file data.
static int local_stat(const char *path, struct stat *st) {
    const int fd = open(path, KOVA_HOST_LOOK | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return errno;
    int err = 0;
    if (fstat(fd, st) != 0) err = errno;
    else if (S_ISLNK(st->st_mode) || !local_file(fd)) err = ENOTSUP;
    close(fd);
    return err;
}

bool kovac_host_root_owned(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0 || st.st_uid != 0 || (st.st_mode & (S_IWGRP | S_IWOTH)) ||
        !(S_ISREG(st.st_mode) || S_ISDIR(st.st_mode))) return false;
    return access(path, W_OK) != 0 && (errno == EACCES || errno == EPERM || errno == EROFS);
}

int32_t kovac_host_stat(const uint8_t *path, size_t path_len, int32_t fd, int64_t *out, size_t out_len) {
    if (out_len < 7) return EINVAL;
    struct stat st;
    if (fd >= 0) {
        if (fstat(fd, &st) != 0) return errno;
    } else {
        if (memchr(path, 0, path_len) != NULL) return EINVAL;
        char *z = strndup((const char *)path, path_len);
        if (z == NULL) return ENOMEM;
        const int err = fd == -2 ? local_stat(z, &st) : (stat(z, &st) == 0 ? 0 : errno);
        free(z);
        if (err) return err;
    }
    int64_t kind = 10;
    switch (st.st_mode & S_IFMT) {
    case S_IFBLK: kind = 0; break;
    case S_IFCHR: kind = 1; break;
    case S_IFDIR: kind = 2; break;
    case S_IFIFO: kind = 3; break;
    case S_IFLNK: kind = 4; break;
    case S_IFREG: kind = 5; break;
    case S_IFSOCK: kind = 6; break;
#ifdef S_IFWHT
    case S_IFWHT: kind = 7; break;
#endif
    }
    if (out_len >= 8) out[7] = (int64_t)st.st_dev;
    out[0] = kind;
    out[1] = (int64_t)st.st_ino;
    out[2] = (int64_t)st.st_size;
    out[3] = (int64_t)st.st_mtim.tv_sec;
    out[4] = (int64_t)st.st_mtim.tv_nsec;
    out[5] = (int64_t)st.st_ctim.tv_sec;
    out[6] = (int64_t)st.st_ctim.tv_nsec;
    return 0;
}
