// Print just after the kernel assigns a number, before the runtime can move it.
#define _GNU_SOURCE
#include "runtime/object.c"
#include <assert.h>

static uint8_t printed;
int __real_openat(int, const char *, int, mode_t);
int __wrap_openat(int parent, const char *path, int flags, mode_t mode) {
    int fd = __real_openat(parent, path, flags, mode);
    if (fd >= 0 && strcmp(path, "output") == 0)
        printed = kova_os_print_write(NULL, false, (const uint8_t *)"print", 5, "print");
    return fd;
}

int main(void) {
    close(STDOUT_FILENO);
    kova_start();
    const kova_string path = KOVA_STRING("output", 6);
    uint8_t kind;
    int fd = kova_native_os_open(NULL, &path, 1, 0600, &kind, "open");
    assert(fd >= 3);
    assert(lseek(fd, 0, SEEK_END) == 0);
    assert(printed == kova_os_failure(EBADF));
    assert(close(fd) == 0);
}
