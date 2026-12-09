// What the OS itself decides of a time a file system can't hold, which `fs::set_mtime` gives it,
// so the test checks each OS's answer where it runs; who runs it and who owns a file, as the
// superuser is refused nothing; and a file's access time, which `std::fs` doesn't give.
#include <unistd.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
// struct stat's access time as Linux's C library names it; macOS's calls it st_atimespec.
#ifdef __APPLE__
#define st_atim st_atimespec
#endif
#ifdef __linux__
// A time past the file system's range is kept as the nearest end of it.
#define CLAMPS_TO_RANGE 1
#else
// Not known: the test asks nothing of a time past the file system's range.
#define CLAMPS_TO_RANGE 0
#endif

// The user id of the owner of what is at `path`, through links; -1 where nothing is there.
static inline int64_t owner_of(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 ? (int64_t)st.st_uid : -1;
}

// Sets the access time of the file at `path` to `seconds` from 1970 and `nanos` past them,
// its modification time left as it was: 0, or -1 where it fails.
static inline int32_t set_atime(const char *path, int64_t seconds, int64_t nanos) {
    const struct timespec times[2] = {{(time_t)seconds, (long)nanos}, {0, UTIME_OMIT}};
    return utimensat(AT_FDCWD, path, times, 0) == 0 ? 0 : -1;
}

// The access time of what is at `path`, in nanoseconds from 1970; -1 where nothing is there.
static inline int64_t atime_of(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    return (int64_t)st.st_atim.tv_sec * 1000000000 + (int64_t)st.st_atim.tv_nsec;
}
