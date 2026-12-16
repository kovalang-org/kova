// A whole read saw a byte past its limit (`std::IoError.of`).
#define KOVA_READ_TOO_LARGE 18
#define KOVA_UNEXPECTED_EOF 19
#define KOVA_CROSS_DEVICE 20
#define KOVA_SAME_DIRECTORY 21
#define KOVA_ATOMIC_MOVE_UNAVAILABLE 22

// The reasons `std::IoError.Cancelled` and `TimedOut` give, as `std::os`'s `stopped` gives
// them (`IoError.of`).
#define KOVA_CANCELLED 10
#define KOVA_TIMED_OUT 11

// `Io.file_open` modes for read/write opens that keep what is already there.
#define KOVA_OPEN_RANDOM_FAIL 4
#define KOVA_OPEN_RANDOM_CREATE 5

// A failure of the OS, `errno` `e`, as the functions of `std::os` give it, which
// `IoError.of` reads: 1 no space, 2 not open, 3 the device, 4 another, 5 no
// such file, 6 permission denied, 7 the file exists, 8 a directory, 9 not a directory, 16
// a directory not empty.
KOVA_FN uint8_t kova_os_failure(int e) {
    switch (e) {
    case ENOTEMPTY:
        return 16;
    case ENOSPC:
    case EDQUOT:
    case EFBIG:
        return 1;
    case EBADF:
        return 2;
    case EIO:
        return 3;
    case ENOENT:
        return 5;
    case EACCES:
    case EPERM:
        return 6;
    case EEXIST:
        return 7;
    case EISDIR:
        return 8;
    case ENOTDIR:
        return 9;
    default:
        return 4;
    }
}

// Unless the OS names it otherwise (`os/sys.h`).
#ifndef environ
extern char **environ;
#endif

// Whether the environment has the variable `name`, and if so, its value in `*out`, a view
// that lives as long as the program. A name that is empty or holds `=` is never set.
KOVA_FN bool kova_env(kova_string name, kova_string *out) {
    *out = (kova_string){(const uint8_t *)"", 0, 0};
    if (name.len == 0 || memchr(name.ptr, '=', name.len) != NULL) return false;
    for (char **e = environ; *e != NULL; e++) {
        const char *s = *e;
        const size_t n = strlen(s);
        if (n > name.len && s[name.len] == '=' && memcmp(s, name.ptr, name.len) == 0) {
            *out = (kova_string){(const uint8_t *)s + name.len + 1, n - name.len - 1, 0};
            return true;
        }
    }
    return false;
}

// `os::has_env(name)`.
KOVA_RT bool kova_native_os_has_env(const kova_string *name, const char *at) {
    (void)at;
    kova_string v;
    return kova_env(*name, &v);
}

// `os::env(name)`: a copy of the variable's value, empty when it isn't set, into `*out`, the
// result's home, which holds nothing yet: unlike a `mut String`'s, nothing there is dropped.
KOVA_RT void kova_native_os_env_into(kova_string *out, const kova_string *name, const char *at) {
    kova_string v;
    kova_env(*name, &v);
    *out = kova_clone_string(v, at);
}

// One allocation owns the job and its NUL-terminated path, even when a
// stopped caller leaves the job on a helper indefinitely.
static void *kova_disk_path(size_t size, kova_string path, const char *at) {
    if (path.len > 0 && memchr(path.ptr, 0, path.len) != NULL) return NULL;
    void *job = kova_alloc(size + path.len + 1, at);
    char *name = (char *)job + size;
    if (path.len > 0) memcpy(name, path.ptr, path.len);
    name[path.len] = 0;
    return job;
}

// A caller with no job to keep needs only the path.
KOVA_FN char *kova_c_path(kova_string path, const char *at) {
    return kova_disk_path(0, path, at);
}

// `fd` moved past the standard streams' numbers, as `kova_native_os_open` does, since a drop leaves
// those open: the number, or -1 with `errno` set, `fd` closed either way.
KOVA_FN int kova_fd_move_above_stdio(int fd, bool disk) {
    if (fd < 0 || fd >= 3) return fd;
    const int moved = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    const int e = errno;
    if (disk) kova_disk_close(fd);
    else close(fd);
    errno = e;
    return moved;
}

KOVA_FN int kova_fd_above_stdio(int fd) {
    return kova_fd_move_above_stdio(fd, false);
}

// `os::open(stop, path, how, mode, mut read_kind)`: the file at `path` opened to read (`how` 0), or to
// write, created if missing with the permission bits `mode` less the umask, and emptied (1),
// appended to (2), or refused when it exists (3); or for random access (4, 5).
// Its file descriptor, or the failure,
// negative. A directory opened to read fails here, not at the first read. A path that holds
// a NUL names no file C can open: another failure. A file never gets a standard stream's
// number, 0, 1 or 2, though one was closed as the program started: a drop leaves those open.
// `*read_kind` classifies nonempty regular files from the same `fstat` that rejects directories.
// Zero leaves later reads to classify the fd when needed: a kernel file that makes its bytes
// as it is read may show none (Linux's `/proc/kmsg`, a tracing `trace_pipe`).
#define KOVA_OPEN_LOCK 6
#define KOVA_READ_ALL_INITIAL_CAP 4096
enum { KOVA_OPEN_DIR = 7, KOVA_OPEN_ENTRY_READER, KOVA_OPEN_ENTRY_WRITER, KOVA_OPEN_ENTRY_LOCK, KOVA_OPEN_CREATE_LOCK };
enum { KOVA_READ_UNCLASSIFIED, KOVA_READ_REGULAR, KOVA_READ_SMALL_REGULAR };
struct kova_open_result {
    int32_t fd;
    uint8_t read_kind;
    uint64_t dev, ino; // For a lock: identify aliases by the opened inode.
};

struct kova_open_job {
    struct kova_disk_owned work;
    uint8_t how;
    mode_t mode;
    struct kova_open_result result;
    int parent;
    bool close_parent;
};

static struct kova_open_result kova_open_path(const char *path, uint8_t how, mode_t permissions) {
    const int write_how = how == 1 ? O_TRUNC : how == 2 ? O_APPEND : O_EXCL;
    const bool random = how == KOVA_OPEN_RANDOM_FAIL || how == KOVA_OPEN_RANDOM_CREATE;
    // Check the opened inode, not the path. Don't block opening a FIFO or acquire a terminal.
    const int mode = how == KOVA_OPEN_LOCK ? O_RDWR | O_CREAT :
                     random ? O_RDWR | O_NONBLOCK | O_NOCTTY | (how == KOVA_OPEN_RANDOM_CREATE ? O_CREAT : 0)
                            : how == 0 ? O_RDONLY : O_WRONLY | O_CREAT | write_how;
    const int flags = O_CLOEXEC | mode;
    int fd;
    do fd = KOVA_SYS_OPEN(path, flags, permissions);
    while (fd < 0 && errno == EINTR);
    // Do not leave a file in a closed standard stream while fstat stalls:
    // its caller can already have returned and be using that stream.
    fd = kova_fd_move_above_stdio(fd, true);
    if (fd < 0) return (struct kova_open_result){.fd = -(int32_t)kova_os_failure(errno)};
    struct kova_open_result result = {.fd = fd};
    struct stat st;
    if (random || how == KOVA_OPEN_LOCK) {
        int r;
        do r = kova_disk_fstat(fd, &st);
        while (r < 0 && errno == EINTR);
        if (r < 0 || (random && !S_ISREG(st.st_mode))) {
            const uint8_t failure = r < 0 ? kova_os_failure(errno) : S_ISDIR(st.st_mode) ? 8 : 4;
            kova_disk_close(fd);
            return (struct kova_open_result){.fd = -(int32_t)failure};
        }
        result.dev = (uint64_t)st.st_dev;
        result.ino = (uint64_t)st.st_ino;
    } else if (how == 0 && kova_disk_fstat(fd, &st) == 0) {
        if (S_ISDIR(st.st_mode)) {
            kova_disk_close(fd);
            return (struct kova_open_result){.fd = -8};
        }
        if (S_ISREG(st.st_mode) && st.st_size > 0) {
            // Room for the bytes, the NUL, and the read that checks for EOF.
            result.read_kind = st.st_size <= KOVA_READ_ALL_INITIAL_CAP - 2
                ? KOVA_READ_SMALL_REGULAR : KOVA_READ_REGULAR;
        }
    }
    return result;
}

// The anchored operations take one entry name only. In particular, an absolute
// path or a trailing slash must not bypass the anchor or the final no-follow.
static bool kova_entry_name(kova_string name) {
    return name.len != 0 && memchr(name.ptr, '/', name.len) == NULL &&
           memchr(name.ptr, 0, name.len) == NULL &&
           !(name.len == 2 && memcmp(name.ptr, "..", 2) == 0);
}

// Both names share one allocation for the duration of a non-detaching disk call.
static char *kova_entry_pair(kova_string from, kova_string to, const char **target, const char *at) {
    if (!kova_entry_name(from) || !kova_entry_name(to)) return NULL;
    char *names = kova_alloc(from.len + to.len + 2, at);
    memcpy(names, from.ptr, from.len);
    names[from.len] = 0;
    char *end = names + from.len + 1;
    memcpy(end, to.ptr, to.len);
    end[to.len] = 0;
    *target = end;
    return names;
}

static struct kova_open_result kova_open_entry(int parent, const char *name, uint8_t how) {
    const bool dir = how == KOVA_OPEN_DIR;
    const bool writer = how == KOVA_OPEN_ENTRY_WRITER;
    const bool create = how == KOVA_OPEN_CREATE_LOCK;
    const int mode = writer ? O_WRONLY | O_CREAT | O_EXCL : create ? O_RDWR | O_CREAT : O_RDONLY;
    const int flags = O_CLOEXEC | O_NONBLOCK | O_NOCTTY | (parent == AT_FDCWD ? 0 : O_NOFOLLOW) |
                      (dir ? O_DIRECTORY : 0) | mode;
    int fd;
    do fd = kova_disk_openat(parent, name, flags, 0666);
    while (fd < 0 && errno == EINTR);
    fd = kova_fd_move_above_stdio(fd, true);
    if (fd < 0) return (struct kova_open_result){.fd = -(int32_t)kova_os_failure(errno)};
    if (dir || writer) return (struct kova_open_result){.fd = fd};

    struct stat st;
    int r;
    do r = kova_disk_fstat(fd, &st);
    while (r < 0 && errno == EINTR);
    const bool reader = how == KOVA_OPEN_ENTRY_READER;
    if (r < 0 || !(S_ISREG(st.st_mode) || (S_ISDIR(st.st_mode) && !reader && !create))) {
        const uint8_t failure = r < 0 ? kova_os_failure(errno) : S_ISDIR(st.st_mode) ? 8 : 4;
        kova_disk_close(fd);
        return (struct kova_open_result){.fd = -(int32_t)failure};
    }
    return (struct kova_open_result){.fd = fd, .dev = (uint64_t)st.st_dev, .ino = (uint64_t)st.st_ino};
}

// A stopped caller can drop its Dir before the open returns. Only detach when
// the job has its own reference to the directory, not the caller's fd number.
static int kova_open_parent(int parent, const struct kova_stop *stop, bool *close_parent) {
    *close_parent = parent != AT_FDCWD && stop != NULL;
    return *close_parent ? fcntl(parent, F_DUPFD_CLOEXEC, 3) : parent;
}

static void kova_open_run(void *data) {
    struct kova_open_job *job = data;
    const char *name = (const char *)(job + 1);
    job->result = job->how >= KOVA_OPEN_DIR ? kova_open_entry(job->parent, name, job->how)
                                           : kova_open_path(name, job->how, job->mode);
}

static void kova_open_discard(void *data) {
    struct kova_open_job *job = data;
    if (job->result.fd >= 0) kova_disk_close(job->result.fd);
    if (job->close_parent) kova_disk_close(job->parent);
    free(job);
}

static struct kova_open_result kova_open_until(const struct kova_stop *stop, kova_string path, int parent, uint8_t how, mode_t mode, const char *at) {
    struct kova_open_job *job = kova_disk_path(sizeof *job, path, at);
    if (job == NULL) return (struct kova_open_result){.fd = -4};
    *job = (struct kova_open_job){.work = {.run = kova_open_run, .discard = kova_open_discard},
                                 .how = how, .mode = mode, .result.fd = -1};
    job->parent = kova_open_parent(parent, stop, &job->close_parent);
    if (job->close_parent && job->parent < 0) {
        const uint8_t failure = kova_os_failure(errno);
        free(job);
        return (struct kova_open_result){.fd = -(int32_t)failure};
    }
    const uint8_t stopped = kova_disk_until(&job->work, stop, at);
    if (stopped != 0) return (struct kova_open_result){.fd = -(int32_t)stopped};
    const struct kova_open_result result = job->result;
    job->result.fd = -1;
    kova_open_discard(job);
    return result;
}

KOVA_RT int32_t kova_native_os_open(void *stop, const kova_string *path, uint8_t how, uint32_t mode, uint8_t *read_kind, const char *at) {
    const struct kova_open_result result = kova_open_until(stop, *path, AT_FDCWD, how, (mode_t)mode, at);
    *read_kind = result.read_kind;
    return result.fd;
}

KOVA_RT int32_t kova_native_os_open_entry(void *world, void *stop, int32_t parent, const kova_string *name, uint8_t how, const char *at) {
    if (world != NULL || how > 2 || (parent >= 0 && !kova_entry_name(*name))) return -4;
    // The caller checks for a stop first. Exclusive creation must report
    // whether it made the name, so it cannot detach during openat.
    if (how == 2) stop = NULL;
    return kova_open_until(stop, *name, parent < 0 ? AT_FDCWD : parent, KOVA_OPEN_DIR + how, 0, at).fd;
}

// `os::cwd(mut text)`: the working directory into `*out`, an owned string, and 0, or the
// failure, with `*out` left as it was. `$PWD` where it is absolute and names the directory
// `.` names, the same device and inode, as a shell keeps it through a link, else `getcwd`,
// as Go's `os.Getwd`. A directory removed under the program is `ENOENT`, no such file.
KOVA_RT uint8_t kova_os_cwd(kova_string *out, const char *at) {
    kova_string pwd;
    struct stat named, dot;
    // `pwd` is a view into the environment, so it ends in a NUL.
    if (kova_env(KOVA_STRING("PWD", 3), &pwd) && pwd.len > 0 && pwd.ptr[0] == '/' && KOVA_SYS_STAT((const char *)pwd.ptr, &named) == 0 && KOVA_SYS_STAT(".", &dot) == 0 && named.st_dev == dot.st_dev && named.st_ino == dot.st_ino) {
        kova_drop_string(out);
        *out = kova_clone_string(pwd, at);
        return 0;
    }
    for (size_t cap = 256;; cap *= 2) {
        char *buf = kova_alloc(cap, at);
        if (kova_disk_getcwd(buf, cap) != NULL) {
            kova_drop_string(out);
            *out = (kova_string){(const uint8_t *)buf, strlen(buf), cap};
            return 0;
        }
        const int e = errno;
        free(buf);
        if (e != ERANGE) return kova_os_failure(e);
    }
}

// `os::realpath(path, mut text)`: `path` absolute, clean, with every link resolved, into
// `*out`, an owned string, and 0, or the failure, with `*out` left as it was. A part that
// is missing, `ENOENT`, or a file where a directory should be, `ENOTDIR`, is 5, no such
// file, which `fs::realpath` gives as null. A path that holds a NUL is another failure.
KOVA_RT uint8_t kova_native_os_realpath(const kova_string *path, kova_string *out, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    char *real = KOVA_SYS_REALPATH(p);
    const int e = errno;
    free(p);
    if (real == NULL) return e == ENOTDIR ? 5 : kova_os_failure(e);
    kova_drop_string(out);
    const size_t len = strlen(real);
    // musl preserves a double leading slash. A clean Kova path has just one root slash.
    const size_t extra = real[1] == '/';
    if (extra) memmove(real, real + 1, len);
    *out = (kova_string){(const uint8_t *)real, len - extra, len + 1};
    return 0;
}

// The kind of a file, of mode `m`, as `fs::Kind` numbers it from 1: a file, a directory, a
// link, another (a device, a pipe, a socket).
KOVA_FN uint8_t kova_os_kind(mode_t m) {
    return S_ISREG(m) ? 1 : S_ISDIR(m) ? 2 : S_ISLNK(m) ? 3 : 4;
}

KOVA_FN void kova_stat_fields(const struct stat *st, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    *kind = kova_os_kind(st->st_mode);
    *size = (uint64_t)st->st_size;
    *mode = (uint32_t)(st->st_mode & 0777);
    *seconds = (int64_t)st->KOVA_SYS_STAT_MTIME.tv_sec;
    *nanos = (uint32_t)st->KOVA_SYS_STAT_MTIME.tv_nsec;
}

// `os::stat(path, follow, mut kind, mut size, mut mode, mut seconds, mut nanos)`: what is at
// `path`, through a link at its last name with `follow`, else that link itself, as `lstat`.
// A trailing slash follows the link in both calls and requires a directory. On success, fills
// in the kind (`kova_os_kind`), size, nine permission bits and modification time to the
// nanosecond and returns 0. Otherwise the failure: 5 for `ENOENT` or `ENOTDIR`.
KOVA_RT uint8_t kova_native_os_stat(const kova_string *path, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    struct stat st;
    const bool slash = path->len > 0 && path->ptr[path->len - 1] == '/';
    const int r = follow || slash ? KOVA_SYS_STAT(p, &st) : kova_disk_fstatat(AT_FDCWD, p, &st, AT_SYMLINK_NOFOLLOW);
    const int e = errno;
    free(p);
    if (r != 0) return e == ENOTDIR ? 5 : kova_os_failure(e);
    kova_stat_fields(&st, kind, size, mode, seconds, nanos);
    return 0;
}

// A descriptor's own inode, even after its name is removed or replaced.
KOVA_FN uint8_t kova_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    struct stat st;
    int r;
    do r = kova_disk_fstat(fd, &st);
    while (r < 0 && errno == EINTR);
    if (r < 0) return kova_os_failure(errno);
    kova_stat_fields(&st, kind, size, mode, seconds, nanos);
    return 0;
}

// A single descriptor observation, including the identity and file times.
KOVA_RT uint8_t kova_os_file_snapshot(void *world, int32_t fd, uint64_t *dev, uint64_t *ino, uint64_t *size,
                                      int64_t *atime, uint32_t *ananos, int64_t *mtime, uint32_t *mnanos,
                                      int64_t *ctime, uint32_t *cnanos, const char *at) {
    (void)at;
    if (world != NULL) return 4;
    struct stat st;
    int r;
    do r = kova_disk_fstat(fd, &st);
    while (r < 0 && errno == EINTR);
    if (r < 0) return kova_os_failure(errno);
    *dev = (uint64_t)st.st_dev;
    *ino = (uint64_t)st.st_ino;
    *size = (uint64_t)st.st_size;
    *atime = (int64_t)st.KOVA_SYS_STAT_ATIME.tv_sec;
    *ananos = (uint32_t)st.KOVA_SYS_STAT_ATIME.tv_nsec;
    *mtime = (int64_t)st.KOVA_SYS_STAT_MTIME.tv_sec;
    *mnanos = (uint32_t)st.KOVA_SYS_STAT_MTIME.tv_nsec;
    *ctime = (int64_t)st.KOVA_SYS_STAT_CTIME.tv_sec;
    *cnanos = (uint32_t)st.KOVA_SYS_STAT_CTIME.tv_nsec;
    return 0;
}

KOVA_RT uint8_t kova_os_file_touch_atime(void *world, int32_t fd, const char *at) {
    (void)at;
    if (world != NULL) return 4;
    const struct timespec times[2] = {{.tv_nsec = UTIME_NOW}, {.tv_nsec = UTIME_OMIT}};
    int r;
    do r = kova_disk_futimens(fd, times);
    while (r < 0 && errno == EINTR);
    return r == 0 ? 0 : kova_os_failure(errno);
}

// A name in a directory being listed, and its kind.
struct kova_dir_name {
    kova_string name;
    uint8_t kind;
};

static int kova_dir_name_order(const void *a, const void *b) {
    return kova_cmp_string(((const struct kova_dir_name *)a)->name, ((const struct kova_dir_name *)b)->name);
}

static void kova_dir_names_free(struct kova_dir_name *items, size_t n) {
    for (size_t i = 0; i < n; i++) kova_drop_string(&items[i].name);
    free(items);
}

// The names in the directory `d`, but `.` and `..`, each an owned string, into `*names`, and
// their count into `*count`; 0, or the `errno` of a failed read, with nothing kept. Each kind
// is the entry's own, a link's too: the OS's `d_type`, or `lstat`'s where it gives none. A
// name whose `lstat` fails is left out by existing listings; a walk reports the failure.
static int kova_dir_names(DIR *d, struct kova_dir_name **names, size_t *count, bool strict, const char *at) {
    struct kova_dir_name *items = NULL;
    size_t n = 0, cap = 0;
    int e;
    for (;;) {
        errno = 0;
        const struct dirent *ent = kova_disk_readdir(d);
        if (ent == NULL) {
            e = errno;
            break;
        }
        const char *s = ent->d_name;
        if (s[0] == '.' && (s[1] == 0 || (s[1] == '.' && s[2] == 0))) continue;
        uint8_t kind = ent->d_type == DT_REG ? 1 : ent->d_type == DT_DIR ? 2 : ent->d_type == DT_LNK ? 3 : 4;
        if (ent->d_type == DT_UNKNOWN) {
            struct stat st;
            if (kova_disk_fstatat(dirfd(d), s, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                if (!strict) continue;
                e = errno;
                break;
            }
            kind = kova_os_kind(st.st_mode);
        }
        if (n == cap) {
            cap = cap == 0 ? 16 : cap * 2;
            items = kova_resize(items, cap, sizeof *items, at);
        }
        items[n++] = (struct kova_dir_name){kova_clone_string(KOVA_STRING(s, strlen(s)), at), kind};
    }
    if (e != 0) {
        kova_dir_names_free(items, n);
        return e;
    }
    *names = items;
    *count = n;
    return 0;
}

// `os::readdir(path, mut text)`: what the directory at `path` holds, sorted by bytes, into
// `*out`, an owned string, each entry its kind (`kova_os_kind`), its name and a NUL, and 0,
// or the failure, with `*out` left as it was: 5 where nothing is there, as `os::stat`; 9
// where a file is, through links.
struct kova_readdir_job {
    const char *path, *at;
    int parent;
    struct kova_dir_name *names;
    size_t count;
    uint8_t failure;
};

static void kova_readdir_run(void *data) {
    struct kova_readdir_job *job = data;
    // For an anchor, open `.` to get an independent directory offset. A
    // duplicate fd would share it and interfere with repeated/concurrent scans.
    const bool anchored = job->parent != AT_FDCWD;
    int fd;
    do fd = kova_disk_openat(job->parent, job->path, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    while (fd < 0 && errno == EINTR);
    fd = kova_fd_move_above_stdio(fd, true);
    if (fd < 0) {
        const int e = errno;
        // The path API treats a non-directory before the leaf as missing.
        struct stat st;
        job->failure = !anchored && e == ENOTDIR && KOVA_SYS_STAT(job->path, &st) != 0
            ? 5 : kova_os_failure(e);
        return;
    }
    DIR *d = kova_disk_fdopendir(fd);
    if (d == NULL) {
        const int e = errno;
        kova_disk_close(fd);
        job->failure = kova_os_failure(e);
        return;
    }
    const int e = kova_dir_names(d, &job->names, &job->count, anchored, job->at);
    kova_disk_closedir(d);
    job->failure = e != 0 ? kova_os_failure(e) : 0;
}

static uint8_t kova_readdir_at(int parent, const char *path, kova_string *out, const char *at) {
    struct kova_readdir_job job = {.path = path, .at = at, .parent = parent};
    (void)kova_disk_job(kova_readdir_run, &job, NULL, at);
    if (job.failure != 0) return job.failure;
    struct kova_dir_name *names = job.names;
    const size_t count = job.count;
    // An empty directory's `names` is NULL, which `qsort` may not be given.
    if (count > 1) qsort(names, count, sizeof *names, kova_dir_name_order);
    struct kova_bytes packed = {0};
    for (size_t i = 0; i < count; i++) {
        kova_putc(&packed, (char)names[i].kind);
        kova_put(&packed, names[i].name.ptr, names[i].name.len);
        kova_putc(&packed, 0);
        kova_drop_string(&names[i].name);
    }
    free(names);
    kova_drop_string(out);
    *out = kova_bytes_string(packed);
    return 0;
}

KOVA_RT uint8_t kova_native_os_readdir(const kova_string *path, kova_string *out, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    const uint8_t failure = kova_readdir_at(AT_FDCWD, p, out, at);
    free(p);
    return failure;
}

KOVA_RT uint8_t kova_native_os_readdir_entry(int32_t parent, kova_string *out, const char *at) {
    return kova_readdir_at(parent, ".", out, at);
}

// One level of a walk. `dir` is the real disk's open directory, or `node` is the
// simulated disk's stable node number. `path` is for display, never for descent.
struct kova_walk_dir {
    struct kova_walk_dir *parent;
    DIR *dir;
    size_t node;
    kova_string path;
    struct kova_dir_name *names;
    size_t count, next, depth;
};

struct kova_walk_job {
    struct kova_disk_owned work;
    int parent;
    bool close_parent;
    DIR *dir;
    struct kova_dir_name *names;
    size_t count;
    uint8_t failure;
};

static void kova_walk_dir_discard(void *data) {
    struct kova_walk_job *job = data;
    if (job->close_parent) kova_disk_close(job->parent);
    if (job->dir != NULL) kova_disk_closedir(job->dir);
    kova_dir_names_free(job->names, job->count);
    free(job);
}

static void kova_walk_dir_run(void *data) {
    struct kova_walk_job *job = data;
    const int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (job->parent == AT_FDCWD ? 0 : O_NOFOLLOW);
    int fd;
    do fd = kova_disk_openat(job->parent, (const char *)(job + 1), flags, 0);
    while (fd < 0 && errno == EINTR);
    fd = kova_fd_move_above_stdio(fd, true);
    if (fd < 0) job->failure = kova_os_failure(errno);
    if (job->close_parent) {
        kova_disk_close(job->parent);
        job->close_parent = false;
    }
    if (fd < 0) return;
    job->dir = kova_disk_fdopendir(fd);
    if (job->dir == NULL) {
        job->failure = kova_os_failure(errno);
        kova_disk_close(fd);
        return;
    }
#ifdef KOVA_CHECKED_HEAP
    const char *site = kova_heap_snapshot_site;
#else
    const char *site = "a directory snapshot";
#endif
    const int e = kova_dir_names(job->dir, &job->names, &job->count, true, site);
    if (e != 0) {
        kova_disk_closedir(job->dir);
        job->dir = NULL;
        job->failure = kova_os_failure(e);
    } else if (job->count > 1) qsort(job->names, job->count, sizeof *job->names, kova_dir_name_order);
}

KOVA_FN uint8_t kova_walk_real_dir(struct kova_walk_dir *level, kova_string name, const struct kova_stop *stop, const char *at) {
    struct kova_walk_job *job = kova_disk_path(sizeof *job, name, at);
    if (job == NULL) return 4;
    *job = (struct kova_walk_job){.work = {.run = kova_walk_dir_run, .discard = kova_walk_dir_discard}, .parent = AT_FDCWD};
    if (level->parent != NULL) {
        // A stop drops the entire walk. Neither the parent's DIR nor the
        // child's name in its listing can be borrowed across that drop.
        job->parent = dirfd(level->parent->dir);
        if (stop != NULL) {
            job->parent = fcntl(job->parent, F_DUPFD_CLOEXEC, 3);
            if (job->parent < 0) {
                const uint8_t failure = kova_os_failure(errno);
                free(job);
                return failure;
            }
            job->close_parent = true;
        }
    }
    const uint8_t stopped = kova_disk_until(&job->work, stop, at);
    if (stopped != 0) return stopped;
    const uint8_t failure = job->failure;
    level->dir = job->dir;
    level->names = job->names;
    level->count = job->count;
#ifdef KOVA_CHECKED_HEAP
    if (kova_heap_on) {
        kova_heap_job_block(level->names, false);
        for (size_t i = 0; i < level->count; i++) kova_heap_job_block((void *)level->names[i].name.ptr, false);
    }
#endif
    free(job);
    return failure;
}

// What `mkdir` finding something at `p` (`EEXIST`) means, through links: 0 where it is a
// directory, 7 where it is anything else, a link to nothing too, or the failure of the walk
// through it, as a link too many (`ELOOP`) or a directory that can't be searched.
KOVA_FN uint8_t kova_mkdir_found(const char *p) {
    struct stat st;
    if (KOVA_SYS_STAT(p, &st) == 0) return S_ISDIR(st.st_mode) ? 0 : 7;
    return errno == ENOENT || errno == ENOTDIR ? 7 : kova_os_failure(errno);
}

// Makes the directory `p`, a C string it changes and puts back, and each missing one above
// it, `mode` less the umask, as Go's `MkdirAll`: 0, or the failure; 7 where a file, or
// anything but a directory, is at a part. One already there, through a link too, is success.
static uint8_t kova_mkdir_all(char *p, mode_t mode) {
    if (KOVA_SYS_MKDIR(p, mode) == 0) return 0;
    int e = errno;
    if (e == EEXIST) return kova_mkdir_found(p);
    if (e != ENOENT && e != ENOTDIR) return kova_os_failure(e);
    // The directory above, where the path names one: `p` up to its last name, without the
    // `/`s after or before it.
    size_t end = strlen(p);
    while (end > 1 && p[end - 1] == '/') end--;
    size_t above = end;
    while (above > 0 && p[above - 1] != '/') above--;
    while (above > 1 && p[above - 1] == '/') above--;
    if (above == 0 || (above == 1 && p[0] == '/')) return kova_os_failure(e);
    const char kept = p[above];
    p[above] = 0;
    const uint8_t made = kova_mkdir_all(p, mode);
    p[above] = kept;
    if (made != 0) return made;
    if (KOVA_SYS_MKDIR(p, mode) == 0) return 0;
    e = errno;
    if (e == EEXIST) return kova_mkdir_found(p);
    return kova_os_failure(e);
}

// `os::mkdir(path, mode)`: `path` a directory, as `kova_mkdir_all` makes it, and 0, or the
// failure.
KOVA_RT uint8_t kova_native_os_mkdir(const kova_string *path, uint32_t mode, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    const uint8_t r = kova_mkdir_all(p, (mode_t)mode);
    free(p);
    return r;
}

// `os::remove(path)`: the file, the link (not its target) or the empty directory at `path`
// removed, and 0, or the failure; nothing there, as `os::stat` reads it, is success. A
// directory with entries is 16, not empty, `ENOTEMPTY` or `EEXIST` from `rmdir`. A link to
// a directory followed by `/` is the directory, which neither call removes: 9, not a
// directory, as `rmdir` gives it.
KOVA_RT uint8_t kova_native_os_remove(const kova_string *path, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    int e = KOVA_SYS_UNLINK(p) == 0 ? 0 : errno;
    // A directory: `EISDIR` on Linux, `EPERM` elsewhere; a file `unlink` refused keeps its
    // failure.
    if (e == EISDIR || e == EPERM) {
        if (kova_disk_rmdir(p) == 0) e = 0;
        else if (errno != ENOTDIR) e = errno;
    }
    struct stat st;
    const bool there = e == ENOTDIR && KOVA_SYS_STAT(p, &st) == 0;
    free(p);
    if (there) return 9;
    if (e == 0 || e == ENOENT || e == ENOTDIR) return 0;
    return e == EEXIST ? 16 : kova_os_failure(e);
}

// Removes `name` from the directory `dir`, and where it is a directory, all it holds first,
// never through a link: 0, or the `errno` of the first failure. As Go's `RemoveAll`, a
// failure leaves the other entries still removed, and a directory that can't be read is
// still removed where it is empty. One gone already is success. The names of a directory are
// read before any is removed, as a removal may move the next out of a read's reach. Each
// directory is reached from the descriptor of the one above, held open while what it holds
// is removed, a descriptor a level, so a link put in its place meanwhile is never followed.
static int kova_remove_at(int dir, const char *name, const char *at) {
    if (kova_disk_unlinkat(dir, name, 0) == 0 || errno == ENOENT) return 0;
    const int unlinked = errno;
    // A directory: `EISDIR` on Linux, `EPERM` elsewhere, and `EACCES` where `dir` can't be
    // written, though what the directory holds may be removed.
    if (unlinked != EISDIR && unlinked != EPERM && unlinked != EACCES) return unlinked;
    int e = 0;
    const int fd = kova_disk_openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0);
    DIR *d = fd < 0 ? NULL : kova_disk_fdopendir(fd);
    if (fd < 0) {
        // No directory, a link too: `unlinkat`'s failure stands.
        if (errno == ENOENT) return 0;
        if (errno == ENOTDIR || errno == ELOOP) return unlinked;
        e = errno;
    } else if (d == NULL) {
        e = errno;
        kova_disk_close(fd);
    } else {
        struct kova_dir_name *names;
        size_t count;
        e = kova_dir_names(d, &names, &count, false, at);
        if (e == 0) {
            for (size_t i = 0; i < count; i++) {
                const int r = kova_remove_at(dirfd(d), (const char *)names[i].name.ptr, at);
                if (e == 0) e = r;
                kova_drop_string(&names[i].name);
            }
            free(names);
        }
        kova_disk_closedir(d);
    }
    if (kova_disk_unlinkat(dir, name, AT_REMOVEDIR) == 0 || errno == ENOENT) return 0;
    return e != 0 ? e : errno;
}

// `os::remove_tree(path)`: what is at `path` removed, and everything under it, never through
// a link, and 0, or the failure; nothing there is success, as `os::remove`'s. Its last name
// is read without the `/`s after it, so a link followed by `/` is the link, removed.
KOVA_RT uint8_t kova_native_os_remove_tree(const kova_string *path, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    size_t end = path->len;
    while (end > 1 && p[end - 1] == '/') end--;
    p[end] = 0;
    const int e = kova_remove_at(AT_FDCWD, p, at);
    free(p);
    if (e == 0 || e == ENOTDIR) return 0;
    return e == EEXIST ? 16 : kova_os_failure(e);
}

// Borrow the anchor through the mutation; an in-flight call must report its result.
KOVA_RT uint8_t kova_native_os_edit_entry(int32_t parent, const kova_string *name, uint8_t how, const char *at) {
    if (how > 2 || !kova_entry_name(*name)) return 4;
    char *p = kova_c_path(*name, at);
    int r;
    do r = how == 0 ? kova_disk_mkdirat(parent, p, 0777) : kova_disk_unlinkat(parent, p, how == 2 ? AT_REMOVEDIR : 0);
    while (r < 0 && errno == EINTR);
    const int e = errno;
    free(p);
    if (r == 0) return 0;
    // POSIX allows EEXIST or ENOTEMPTY when removing a nonempty directory.
    return how == 2 && e == EEXIST ? 16 : kova_os_failure(e);
}

enum kova_publish_mode { KOVA_LINK_ENTRY, KOVA_MOVE_NOREPLACE, KOVA_MOVE_REPLACE };

// Borrow both anchors through the system call; do not abandon a mutation in flight.
static uint8_t kova_publish_entry(int32_t from_dir, kova_string from, int32_t to_dir,
                                  kova_string to, enum kova_publish_mode mode, const char *at) {
    const char *target;
    char *source = kova_entry_pair(from, to, &target, at);
    if (source == NULL) return 4;
    const int r = mode == KOVA_LINK_ENTRY ? kova_disk_linkat(from_dir, source, to_dir, target, 0)
                : mode == KOVA_MOVE_NOREPLACE ? kova_disk_rename_noreplace(from_dir, source, to_dir, target)
                : kova_disk_renameat(from_dir, source, to_dir, target);
    const int e = errno;
    free(source);
    if (r == 0) return 0;
    if (e == EXDEV) return KOVA_CROSS_DEVICE;
    // Linux can use EINVAL for an unsupported flag or a move into the source tree.
    if (mode == KOVA_MOVE_NOREPLACE && (e == ENOSYS || e == ENOTSUP || e == EOPNOTSUPP || e == EINVAL))
        return KOVA_ATOMIC_MOVE_UNAVAILABLE;
    if (mode == KOVA_MOVE_REPLACE && e == EEXIST) return 16;
    return kova_os_failure(e);
}

// `linkat` with no follow flag aliases even a dangling symbolic link itself.
KOVA_RT uint8_t kova_native_os_link_entry(int32_t from_dir, const kova_string *from,
                                         int32_t to_dir, const kova_string *to, const char *at) {
    return kova_publish_entry(from_dir, *from, to_dir, *to, KOVA_LINK_ENTRY, at);
}

KOVA_RT uint8_t kova_native_os_move_entry(int32_t from_dir, const kova_string *from,
                                         int32_t to_dir, const kova_string *to, bool replace, const char *at) {
    if (replace) return kova_publish_entry(from_dir, *from, to_dir, *to, KOVA_MOVE_REPLACE, at);
    // macOS can allow a case-only rename with RENAME_EXCL in the same directory.
    // Compare the held inodes: different descriptors or paths can alias one directory.
    struct stat src, dst;
    int r;
    do r = kova_disk_fstat(from_dir, &src);
    while (r < 0 && errno == EINTR);
    if (r < 0) return kova_os_failure(errno);
    do r = kova_disk_fstat(to_dir, &dst);
    while (r < 0 && errno == EINTR);
    if (r < 0) return kova_os_failure(errno);
    if (src.st_dev == dst.st_dev && src.st_ino == dst.st_ino) return KOVA_SAME_DIRECTORY;
    return kova_publish_entry(from_dir, *from, to_dir, *to, KOVA_MOVE_NOREPLACE, at);
}

// `os::rename(from, to)`: POSIX's `rename`, which replaces a file or an empty directory at
// `to` at once, and 0, or the failure: across devices, `EXDEV`, another (4); onto a directory
// with entries 16, not empty.
KOVA_RT uint8_t kova_native_os_rename(const kova_string *from, const kova_string *to, const char *at) {
    char *a = kova_c_path(*from, at);
    char *b = kova_c_path(*to, at);
    const int e = a == NULL || b == NULL ? EINVAL : KOVA_SYS_RENAME(a, b) == 0 ? 0 : errno;
    free(a);
    free(b);
    if (e == 0) return 0;
    return e == EEXIST ? 16 : kova_os_failure(e);
}

// `os::symlink(target, path)`: a link at `path` to `target`, stored as given, and 0, or the
// failure. A link already at `path` to `target` is success; anything else there is 7. An
// empty target is `ENOENT`, as Linux gives it.
KOVA_RT uint8_t kova_native_os_symlink(const kova_string *target, const kova_string *path, const char *at) {
    char *t = kova_c_path(*target, at);
    char *p = kova_c_path(*path, at);
    int e = t == NULL || p == NULL ? EINVAL : KOVA_SYS_SYMLINK(t, p) == 0 ? 0 : errno;
    if (e == EEXIST) {
        // One byte more than the target, so a longer one doesn't read as the same.
        char *held = kova_alloc(target->len + 1, at);
        const ssize_t n = kova_disk_readlink(p, held, target->len + 1);
        if (n == (ssize_t)target->len && memcmp(held, t, target->len) == 0) e = 0;
        free(held);
    }
    free(t);
    free(p);
    return e == 0 ? 0 : kova_os_failure(e);
}

// `os::readlink(path, mut text)`: the target of the link at `path`, as it holds it, into
// `*out`, an owned string, and 0, or the failure, with `*out` left as it was: 5 where no
// link is there, `EINVAL`, or nothing is, `ENOENT` and `ENOTDIR`.
KOVA_RT uint8_t kova_native_os_readlink(const kova_string *path, kova_string *out, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    for (size_t cap = 256;; cap *= 2) {
        char *buf = kova_alloc(cap, at);
        const ssize_t n = kova_disk_readlink(p, buf, cap);
        if (n < 0) {
            const int e = errno;
            free(buf);
            free(p);
            return e == EINVAL || e == ENOTDIR ? 5 : kova_os_failure(e);
        }
        // Room for the NUL after the bytes: else the target may have been cut short.
        if ((size_t)n < cap) {
            buf[n] = 0;
            free(p);
            kova_drop_string(out);
            *out = (kova_string){(const uint8_t *)buf, (size_t)n, cap};
            return 0;
        }
        free(buf);
    }
}

// `os::same_file(a, b, mut same)`: whether `a` and `b` name one file, through links, the
// same device and inode, into `*same`, and 0, or the failure; nothing at either, as
// `os::stat` reads it, is false.
KOVA_RT uint8_t kova_native_os_same_file(const kova_string *a, const kova_string *b, bool *same, const char *at) {
    struct stat st[2];
    const kova_string *paths[2] = {a, b};
    *same = false;
    for (int i = 0; i < 2; i++) {
        char *p = kova_c_path(*paths[i], at);
        if (p == NULL) return 4;
        const int r = KOVA_SYS_STAT(p, &st[i]);
        const int e = errno;
        free(p);
        if (r == 0) continue;
        return e == ENOENT || e == ENOTDIR ? 0 : kova_os_failure(e);
    }
    *same = st[0].st_dev == st[1].st_dev && st[0].st_ino == st[1].st_ino;
    return 0;
}

// `os::chmod(path, mode)`: the permission bits of what is at `path`, through links, set to
// `mode`, and 0, or the failure.
KOVA_RT uint8_t kova_native_os_chmod(const kova_string *path, uint32_t mode, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    const int e = KOVA_SYS_CHMOD(p, (mode_t)mode) == 0 ? 0 : errno;
    free(p);
    return e == 0 ? 0 : kova_os_failure(e);
}

// `os::set_mtime(path, seconds, nanos)`: the modification time of what is at `path`, through
// links, set to `seconds` from 1970 and `nanos` past them, its access time left as it was
// (`UTIME_OMIT`), and 0, or the failure. The file system keeps it to its own precision and
// range; only the file's owner may set it, whatever its permission bits.
KOVA_RT uint8_t kova_native_os_set_mtime(const kova_string *path, int64_t seconds, uint32_t nanos, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    const struct timespec times[2] = {{.tv_sec = 0, .tv_nsec = UTIME_OMIT}, {.tv_sec = (time_t)seconds, .tv_nsec = (long)nanos}};
    const int e = KOVA_SYS_SET_MTIME(p, times) == 0 ? 0 : errno;
    free(p);
    return e == 0 ? 0 : kova_os_failure(e);
}

// `os::mkdtemp(mut text)`: a new directory, `0700`, `tmp.` and six random letters and
// digits, as `mkdtemp(3)` names it, under `$TMPDIR` where it is set and absolute, else
// `/tmp`, its path into `*out`, an owned string, and 0, or the failure, with `*out` left as
// it was.
KOVA_RT uint8_t kova_os_mkdtemp(kova_string *out, const char *at) {
    (void)at;
    kova_string dir;
    if (!kova_env(KOVA_STRING("TMPDIR", 6), &dir) || dir.len == 0 || dir.ptr[0] != '/') dir = KOVA_STRING("/tmp", 4);
    // `/tmp/` as `/tmp`, and `/` as nothing before the name's `/`.
    while (dir.len > 0 && dir.ptr[dir.len - 1] == '/') dir.len--;
    struct kova_bytes made = {0};
    kova_put(&made, dir.ptr, dir.len);
    kova_puts(&made, "/tmp.XXXXXX");
    kova_putc(&made, 0);
    if (kova_disk_mkdtemp(made.f_items) == NULL) {
        const int e = errno;
        kova_bytes_free(made);
        return kova_os_failure(e);
    }
    made.f_count--;
    kova_drop_string(out);
    *out = kova_bytes_string(made);
    return 0;
}

// `os::sync(fd)`: returns once what was written to `fd` has reached the disk, and gives 0,
// or the failure. Where `fsync` leaves it in the drive's cache, as on macOS, the drive is
// asked first (`kova_sys_drive_flush`), `fsync` the fallback for a file system that refuses.
KOVA_RT uint8_t kova_os_sync(int32_t fd, const char *at) {
    (void)at;
    if (kova_sys_drive_flush(fd)) return 0;
    int r;
    do r = kova_disk_fsync(fd);
    while (r < 0 && errno == EINTR);
    return r == 0 ? 0 : kova_os_failure(errno);
}

// `os::sync_dir(path)`: returns once the names made, renamed or removed in the directory at
// `path`, through links, have reached the disk, and gives 0, or the failure: 5 where nothing
// is there, 9 where a file is. The directory is opened to read, synced as a file is
// (`kova_os_sync`), and closed.
struct kova_sync_dir_job {
    const char *path, *at;
    uint8_t failure;
};

static void kova_sync_dir_run(void *data) {
    struct kova_sync_dir_job *job = data;
    int fd;
    do fd = kova_disk_openat(AT_FDCWD, job->path, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) {
        job->failure = kova_os_failure(errno);
        return;
    }
    job->failure = kova_os_sync(fd, job->at);
    kova_disk_close(fd);
}

KOVA_RT uint8_t kova_native_os_sync_dir(const kova_string *path, const char *at) {
    char *p = kova_c_path(*path, at);
    if (p == NULL) return 4;
    struct kova_sync_dir_job job = {.path = p, .at = at};
    (void)kova_disk_job(kova_sync_dir_run, &job, NULL, at);
    free(p);
    return job.failure;
}


// `fs::Draft` on the real disk: a file written beside the one it replaces and renamed
// over it at `finish`. Where the system has `O_TMPFILE` (Linux), the draft starts as an
// unnamed file.

// The system's secure generator (`os/sys.h`), defined after.
KOVA_FN int kova_secure_fill(uint8_t *p, size_t n);

// The most links a draft's path follows, Linux's, as a walk does.
#define KOVA_DRAFT_HOPS 40

// A hidden name for a draft of the file named `name`, `.<name>.<random>.draft`, into `out`,
// of `KOVA_DRAFT_NAME` bytes: 0, or the `errno` of the secure generator. The random part is
// 96 bits, 16 letters, digits, `-` and `_`, so no other user guesses it; `name` is cut to 200
// bytes, so the whole stays under Linux's 255.
#define KOVA_DRAFT_NAME 256
KOVA_FN int kova_draft_name(char *out, const char *name) {
    static const char letters[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    uint8_t bits[16];
    const int e = kova_secure_fill(bits, sizeof bits);
    if (e != 0) return e;
    char random[sizeof bits + 1];
    for (size_t i = 0; i < sizeof bits; i++) random[i] = letters[bits[i] & 63];
    random[sizeof bits] = 0;
    snprintf(out, KOVA_DRAFT_NAME, ".%.200s.%s.draft", name, random);
    return 0;
}

// A new hidden file in `dir` for a draft of the file named `name`, made with `O_EXCL` and
// `mode` under the umask, its name into `hidden`, a new one each time one is taken: its
// descriptor, or -1 with `errno` set.
KOVA_FN int kova_draft_create(int dir, const char *name, char *hidden, mode_t mode) {
    for (int tries = 0; tries < 100; tries++) {
        const int e = kova_draft_name(hidden, name);
        if (e != 0) {
            errno = e;
            return -1;
        }
        int fd;
        do fd = kova_disk_openat(dir, hidden, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode);
        while (fd < 0 && errno == EINTR);
        if (fd >= 0 || errno != EEXIST) return fd;
    }
    errno = EEXIST;
    return -1;
}

// The permission bits a new file made with `asked` gets in `dir`, less the umask and a
// default ACL, into `*mode`, and 0, or the failure: read from a hidden file made there and
// removed at once, never written, as the umask can't be read without changing it for every
// thread.
KOVA_FN uint8_t kova_draft_default_mode(int dir, const char *name, mode_t asked, mode_t *mode) {
    char probe[KOVA_DRAFT_NAME];
    const int fd = kova_draft_create(dir, name, probe, asked);
    if (fd < 0) return kova_os_failure(errno);
    struct stat st;
    const int r = kova_disk_fstat(fd, &st);
    const int e = errno;
    kova_disk_unlinkat(dir, probe, 0);
    kova_disk_close(fd);
    if (r != 0) return kova_os_failure(e);
    *mode = st.st_mode & 0777;
    return 0;
}

// The failure of a draft of `p`, a C string, whose last name is no file's, as `/`, `.`, `..`
// or a name followed by `/`: 8, a directory, where one is there, 9 where something else is,
// or the failure of the walk, as nothing there (5).
KOVA_FN uint8_t kova_draft_named_dir(const char *p) {
    struct stat st;
    if (KOVA_SYS_STAT(p, &st) != 0) return kova_os_failure(errno);
    return S_ISDIR(st.st_mode) ? 8 : 9;
}

// `os::draft_open`: the draft's descriptor, or a negative failure. The directory it goes
// in, held open, goes into `*dir`, its name there into `*name`, and its hidden name, if it
// has one, into `*temp`. A private draft does not follow the last link and starts at `0600`.
// An ordinary draft follows links and starts at `mode` less the umask if unnamed, or at
// most `0600` if named, until `finish` sets its mode. A directory at the path is 8; a
// device, pipe or socket is 4: a rename would put a file in its place, not write to it.
KOVA_RT int32_t kova_native_os_draft_open(const kova_string *path, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, kova_string *temp, const char *at) {
    // A named draft starts at `0600`; `mode` is for an unnamed one (`O_TMPFILE`) alone.
    (void)mode;
    char *p = kova_c_path(*path, at);
    if (p == NULL) return -4;
    if (path->len == 0) {
        free(p);
        return -5;
    }
    int dfd = -1;
    uint8_t failure = 0;
    const char *last = NULL;
    for (unsigned hops = 0;; hops++) {
        char *slash = strrchr(p, '/');
        last = slash == NULL ? p : slash + 1;
        if (*last == 0 || strcmp(last, ".") == 0 || strcmp(last, "..") == 0) {
            failure = kova_draft_named_dir(p);
            break;
        }
        // The directory the last name is in: `/` for `/x`, `.` for `x`.
        const char *in = ".";
        if (slash == p) in = "/";
        else if (slash != NULL) {
            *slash = 0;
            in = p;
        }
        do dfd = kova_disk_openat(AT_FDCWD, in, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
        while (dfd < 0 && errno == EINTR);
        dfd = kova_fd_move_above_stdio(dfd, true);
        if (dfd < 0) {
            failure = kova_os_failure(errno);
            break;
        }
        // Only an ordinary draft follows a final link, from its directory where relative.
        char target[4096];
        const ssize_t n = private_file ? -1 : kova_disk_readlinkat(dfd, last, target, sizeof target);
        if (!private_file && n < 0 && errno != EINVAL) {
            if (errno != ENOENT) failure = kova_os_failure(errno);
            break;
        }
        if (n < 0) {
            struct stat st;
            if (kova_disk_fstatat(dfd, last, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                if (!private_file || errno != ENOENT) failure = kova_os_failure(errno);
            } else if (S_ISDIR(st.st_mode)) failure = 8;
            else if (!S_ISREG(st.st_mode) && !(private_file && S_ISLNK(st.st_mode))) failure = 4;
            break;
        }
        if (hops == KOVA_DRAFT_HOPS || (size_t)n == sizeof target) {
            failure = 4;
            break;
        }
        kova_disk_close(dfd);
        dfd = -1;
        struct kova_bytes next = {0};
        if (n == 0 || target[0] != '/') {
            kova_puts(&next, slash == p ? "" : slash == NULL ? "." : p);
            kova_putc(&next, '/');
        }
        kova_put(&next, target, (size_t)n);
        kova_putc(&next, 0);
        free(p);
        p = next.f_items;
    }
    int fd = -1;
    char hidden[KOVA_DRAFT_NAME] = "";
#ifdef O_TMPFILE
    const char *fds = kova_sys_fd_dir();
    if (failure == 0 && fds != NULL) {
        do fd = kova_disk_openat(dfd, ".", O_TMPFILE | O_WRONLY | O_CLOEXEC, private_file ? 0600 : (mode_t)mode);
        while (fd < 0 && errno == EINTR);
        // An unnamed file is named at `finish` through `kova_sys_fd_dir`, which a container
        // may lack.
        if (fd >= 0 && kova_disk_faccessat(AT_FDCWD, fds, X_OK, 0) != 0) {
            kova_disk_close(fd);
            fd = -1;
            errno = EOPNOTSUPP;
        }
        if (fd < 0 && errno != EOPNOTSUPP && errno != EISDIR && errno != EINVAL) failure = kova_os_failure(errno);
    }
#endif
    // A file system without unnamed files, as NFS: a hidden one.
    if (failure == 0 && fd < 0) {
        fd = kova_draft_create(dfd, last, hidden, 0600);
        if (fd < 0) failure = kova_os_failure(errno);
    }
    // A hidden file made here, which a failure after it removes.
    const bool made = failure == 0 && hidden[0] != 0;
    if (failure == 0) {
        fd = kova_fd_move_above_stdio(fd, true);
        if (fd < 0) failure = kova_os_failure(errno);
    }
    // Creation grants at most 0600. Restore owner bits masked off at creation before any
    // bytes are written; neither the umask nor a default ACL may change the private mode.
    if (failure == 0 && private_file && kova_disk_fchmod(fd, 0600) != 0) failure = kova_os_failure(errno);
    if (failure != 0) {
        if (fd >= 0) kova_disk_close(fd);
        if (made) kova_disk_unlinkat(dfd, hidden, 0);
        if (dfd >= 0) kova_disk_close(dfd);
        free(p);
        return -(int32_t)failure;
    }
    *dir = dfd;
    kova_drop_string(name);
    *name = kova_clone_string((kova_string){(const uint8_t *)last, strlen(last), 0}, at);
    kova_drop_string(temp);
    *temp = kova_clone_string((kova_string){(const uint8_t *)hidden, strlen(hidden), 0}, at);
    free(p);
    return fd;
}

// `os::draft_finish`: the draft `fd` put in place of `name` in `dir`, and 0, or the
// failure. A private draft keeps `0600`; an ordinary one takes the mode of the file it
// replaces, or a new file's made with `mode`. Sync the file, give it a hidden name if unnamed,
// rename it over `name`, then sync the directory. `*temp` is emptied once renamed;
// a hidden name an unnamed draft got is removed where its rename fails.
KOVA_RT uint8_t kova_native_os_draft_finish(int32_t fd, int32_t dir, const kova_string *name, bool private_file, uint32_t mode, kova_string *temp, const char *at) {
    char *target = kova_c_path(*name, at);
    if (target == NULL) return 4;
    uint8_t failure = 0;
    struct stat st;
    bool file = false;
    if (kova_disk_fstatat(dir, target, &st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (S_ISDIR(st.st_mode)) failure = 8;
        file = S_ISREG(st.st_mode);
    }
    if (!private_file) {
        if (failure == 0 && !file && temp->len > 0) failure = kova_draft_default_mode(dir, target, (mode_t)mode, &st.st_mode);
        if (failure == 0 && (file || temp->len > 0) && kova_disk_fchmod(fd, st.st_mode & 0777) != 0) failure = kova_os_failure(errno);
    }
    if (failure == 0) failure = kova_os_sync(fd, at);
    char hidden[KOVA_DRAFT_NAME];
    if (failure == 0 && temp->len > 0) {
        char *named = kova_c_path(*temp, at);
        failure = named == NULL ? 4 : kova_disk_renameat(dir, named, dir, target) == 0 ? 0 : kova_os_failure(errno);
        free(named);
        if (failure == 0) {
            kova_drop_string(temp);
            *temp = KOVA_STRING("", 0);
        }
    } else if (failure == 0) {
        // Unnamed: `draft_open` made it only where the system has `kova_sys_fd_dir`.
        char self[64];
        snprintf(self, sizeof self, "%s/%d", kova_sys_fd_dir(), (int)fd);
        int linked = -1;
        for (int tries = 0; failure == 0 && linked != 0 && tries < 100; tries++) {
            const int e = kova_draft_name(hidden, target);
            if (e != 0) failure = kova_os_failure(e);
            else if ((linked = kova_disk_linkat(AT_FDCWD, self, dir, hidden, AT_SYMLINK_FOLLOW)) != 0 && errno != EEXIST) failure = kova_os_failure(errno);
        }
        if (failure == 0 && linked != 0) failure = 7;
        if (failure == 0 && kova_disk_renameat(dir, hidden, dir, target) != 0) {
            failure = kova_os_failure(errno);
            kova_disk_unlinkat(dir, hidden, 0);
        }
    }
    free(target);
    return failure != 0 ? failure : kova_os_sync(dir, at);
}
