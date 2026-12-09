/* Interpose only the Rust scoreboard binary's std hash key entropy request.
 * The implementation and site are checked against the installed toolchain. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <unistd.h>

ssize_t getrandom(void *buffer, size_t len, unsigned flags) {
    const char *start = getenv("SCORE_HASH_START"), *end = getenv("SCORE_HASH_END");
    Dl_info origin;
    void *ret = __builtin_extract_return_addr(__builtin_return_address(0));
    if (len == 16 && (flags == GRND_NONBLOCK || flags == GRND_INSECURE) && start && end && dladdr(ret, &origin)) {
        const char *exe = getenv("SCORE_HASH_EXE");
        uintptr_t offset = (uintptr_t)ret - (uintptr_t)origin.dli_fbase;
        if (exe && !strcmp(exe, origin.dli_fname) && offset >= strtoull(start, NULL, 16) &&
            offset < strtoull(end, NULL, 16)) {
            const char *seed = getenv("SCORE_HASH_BYTES"), *log = getenv("SCORE_HASH_LOG");
            if (!seed || strlen(seed) != 32 || !log) _exit(111);
            for (size_t i = 0; i < len; ++i) {
                char hex[] = {seed[2*i], seed[2*i+1], 0};
                ((unsigned char *)buffer)[i] = (unsigned char)strtoul(hex, NULL, 16);
            }
            int fd = open(log, O_WRONLY | O_APPEND | O_CLOEXEC);
            if (fd < 0 || write(fd, buffer, len) != (ssize_t)len || close(fd)) _exit(111);
            return len;
        }
    }
    ssize_t (*real)(void *, size_t, unsigned) = dlsym(RTLD_NEXT, "getrandom");
    if (!real) _exit(111);
    return real(buffer, len, flags);
}
