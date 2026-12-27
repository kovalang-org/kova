// Linked only into a recording compiler on x86-64 Linux. Its lock incq
// instructions use absolute addresses so no register has to be reserved.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

// The compiler's default-priority launch constructor can itself run instrumented code.
__attribute__((constructor(103))) static void counters(void) {
    const char *path = getenv("KOVA_COUNTERS");
    int fd = path ? open(path, O_RDWR | O_CLOEXEC) : -1;
    struct stat st;
    void *base = (void *)0x20000000;
    if (fd < 0 || fstat(fd, &st) || st.st_size <= 0 || st.st_size > (1L << 30) ||
        mmap(base, st.st_size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED_NOREPLACE, fd, 0) != base) {
        fputs("cannot map KOVA_COUNTERS for the recording compiler\n", stderr);
        _exit(1);
    }
    close(fd);
}

// Only in the meter: use the runtime's test entry to keep hash-table probes
// repeatable. Other uses of randomness (including in programs it builds) stay real.
extern void kova_start_test_hash(uint64_t seed);
void __wrap_kova_start_hash(void) {
    kova_start_test_hash(964);
}
