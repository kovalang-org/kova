// What the tests ask of the OS that `std::fs` doesn't give: who runs them and a hard link; and a
// file's time set apart from `std::fs`.
#include <unistd.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
// struct stat's modification time as Linux's C library names it; macOS's calls it st_mtimespec.
#ifdef __APPLE__
#define st_mtim st_mtimespec
#endif

// Sets the modification time of the file at `path` to `seconds` from 1970 and `nanos` past
// them, apart from `fs::set_mtime`, and gives the seconds the file system kept, which
// may be fewer where it holds a smaller range; -1 where it fails.
static inline int64_t set_mtime(const char *path, int64_t seconds, int64_t nanos) {
    const struct timespec times[2] = {{0, UTIME_OMIT}, {(time_t)seconds, (long)nanos}};
    struct stat st;
    if (utimensat(AT_FDCWD, path, times, 0) != 0 || stat(path, &st) != 0) return -1;
    return (int64_t)st.st_mtim.tv_sec;
}
