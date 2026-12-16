#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __APPLE__
#define st_atim st_atimespec
#define st_mtim st_mtimespec
#define st_ctim st_ctimespec
#endif

static inline int64_t stamp_ns(struct timespec t) {
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static inline int32_t set_old_atime(const char *path) {
    const struct timespec times[2] = {{1000000000, 0}, {0, UTIME_OMIT}};
    return utimensat(AT_FDCWD, path, times, 0);
}

static inline int64_t atime_ns(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 ? stamp_ns(st.st_atim) : -1;
}

static inline int32_t matches(const char *path, uint64_t dev, uint64_t ino, uint64_t size, int64_t mtime, int64_t ctime) {
    struct stat st;
    return stat(path, &st) == 0 && dev == (uint64_t)st.st_dev && ino == (uint64_t)st.st_ino &&
           size == (uint64_t)st.st_size && mtime == stamp_ns(st.st_mtim) && ctime == stamp_ns(st.st_ctim);
}

static inline int32_t first_free_fd(void) {
    const int fd = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) close(fd);
    return fd;
}
