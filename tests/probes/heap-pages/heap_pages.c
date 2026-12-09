// The checking heap on the system's page, whatever its size: linked against the installed
// static runtime for this machine, as the written route links a program.
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

extern void *kova_resize_aligned(void *, size_t, size_t, const char *, size_t);
extern void kova_free_alloc(void *);
struct kova_native_test_root { void (*plain)(void); void (*simulated)(void *); };
extern int kova_native_tests(int, char **, const struct kova_native_test_root *, size_t, bool);

// Past every page size, so each block is mapped with alignment slack to trim on both sides.
#define ALIGNMENT ((size_t)64 << 10)

#ifdef __APPLE__
static long vm_size_kib(void) {
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) {
        fputs("FAIL: no task_info\n", stderr);
        exit(1);
    }
    return (long)(info.virtual_size >> 10);
}
#else
static long vm_size_kib(void) {
    FILE *f = fopen("/proc/self/status", "r");
    long kib = -1;
    char line[256];
    while (f != NULL && kib < 0 && fgets(line, sizeof line, f) != NULL) (void)sscanf(line, "VmSize: %ld kB", &kib);
    if (f != NULL) fclose(f);
    if (kib < 0) {
        fputs("FAIL: no VmSize in /proc/self/status\n", stderr);
        exit(1);
    }
    return kib;
}
#endif

static void churn(int blocks) {
    for (int i = 0; i < blocks; i++) {
        unsigned char *p = kova_resize_aligned(NULL, 1, 1, "an over-aligned byte", ALIGNMENT);
        p[0] = 1;
        kova_free_alloc(p);
    }
}

// Over-aligned 1-byte blocks, each freed: once the quarantine (8,192 guarded blocks) is full,
// the address space holds steady. Slack trimmed on a smaller page than the system's isn't
// unmapped at all (munmap refuses the address), and leaks the rest of each block's alignment.
static void check_slack(void) {
    churn(12000);
    const long before = vm_size_kib();
    churn(4000);
    const long grown = vm_size_kib() - before;
    printf("4000 over-aligned blocks, each freed: the address space grew %ld KiB\n", grown);
    if (grown >= 4096) {
        fputs("FAIL: the checking heap leaks over-aligned blocks' mappings\n", stderr);
        exit(1);
    }
}

// A freed 1-byte block read at the last byte of its first page: its mapping is that whole page,
// so the fault names the block. Counted in a smaller page than the system's, the fault would be
// past the block's mapping and name nothing.
static void check_fault(void) {
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    volatile unsigned char *p = kova_resize_aligned(NULL, 1, 1, "a freed byte", ALIGNMENT);
    p[0] = 1;
    kova_free_alloc((void *)p);
    (void)p[page - 1];
}

int main(int argc, char **argv) {
    static const struct kova_native_test_root roots[] = {{check_slack, NULL}, {check_fault, NULL}};
    return kova_native_tests(argc, argv, roots, 2, true);
}
