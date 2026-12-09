// Link the installed static runtime and its bundled allocator, not host libc.
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

extern void *kova_resize(void *, size_t, size_t, const char *);
extern void *kova_resize_aligned(void *, size_t, size_t, const char *, size_t);
extern void kova_free_alloc(void *);
struct kova_native_test_root { void (*plain)(void); void (*simulated)(void *); };
extern int kova_native_tests(int, char **, const struct kova_native_test_root *, size_t, bool);

static void check_storage(void) {
    const size_t alignments[] = {32, 64, 4096, 8192, 65536};
    for (size_t a = 0; a < sizeof alignments / sizeof alignments[0]; ++a) {
        const size_t alignment = alignments[a];
        unsigned char *blocks[48]; // span both sampled and unsampled allocations
        for (size_t i = 0; i < sizeof blocks / sizeof blocks[0]; ++i) {
            blocks[i] = kova_resize_aligned(NULL, 1, alignment, "aligned heap probe", alignment);
            assert(((uintptr_t)blocks[i] & (alignment - 1)) == 0);
            blocks[i][alignment - 1] = (unsigned char)(i + 1);
        }
        for (size_t i = 0; i < sizeof blocks / sizeof blocks[0]; ++i) {
            unsigned char *p = kova_resize_aligned(blocks[i], 3, alignment, "aligned heap probe", alignment);
            assert(((uintptr_t)p & (alignment - 1)) == 0);
            assert(p[alignment - 1] == i + 1);
            p[3 * alignment - 1] = 127;
            p = kova_resize_aligned(p, 1, alignment, "aligned heap probe", alignment);
            assert(((uintptr_t)p & (alignment - 1)) == 0);
            assert(p[alignment - 1] == i + 1);
            kova_free_alloc(p);
        }
    }
}

static unsigned char byte_at(size_t i) { return (unsigned char)(i * 7 + i / 4096); }

static long peak_kib(void) {
    FILE *f = fopen("/proc/self/status", "r");
    assert(f != NULL);
    long peak = -1;
    char line[256];
    while (peak < 0 && fgets(line, sizeof line, f)) (void)sscanf(line, "VmHWM: %ld kB", &peak);
    fclose(f);
    assert(peak >= 0);
    return peak;
}

// A block grown by doubling, as a List grows, then shrunk below half, at each alignment:
// every move keeps the bytes and the alignment. Under the bundled heap a large move gives
// the old block's pages back as it copies, so the peak stays near the largest block.
static bool checked;
static void check_growth(void) {
    const size_t last = (size_t)64 << 20;
    const size_t alignments[] = {16, 64, 4096, 65536};
    for (size_t a = 0; a < sizeof alignments / sizeof alignments[0]; ++a) {
        const size_t alignment = alignments[a];
        unsigned char *p = NULL;
        size_t filled = 0;
        for (size_t n = 4096; n <= last; n *= 2) {
            p = alignment == 16 ? kova_resize(p, n, 1, "growth probe")
                                : kova_resize_aligned(p, n, 1, "growth probe", alignment);
            assert(((uintptr_t)p & (alignment - 1)) == 0);
            for (; filled < n; ++filled) p[filled] = byte_at(filled);
        }
        for (size_t i = 0; i < last; ++i) assert(p[i] == byte_at(i));
        if (a == 0 && !checked) assert(peak_kib() < (long)((last >> 10) + ((size_t)16 << 10)));
        const size_t kept = (size_t)5 << 20;
        p = alignment == 16 ? kova_resize(p, kept, 1, "growth probe")
                            : kova_resize_aligned(p, kept, 1, "growth probe", alignment);
        assert(((uintptr_t)p & (alignment - 1)) == 0);
        for (size_t i = 0; i < kept; ++i) assert(p[i] == byte_at(i));
        kova_free_alloc(p);
    }
}

static void check_heap(void) {
    check_growth();
    check_storage();
}

int main(int argc, char **argv) {
    checked = argc == 3;
    static const struct kova_native_test_root root = {check_heap, NULL};
    return kova_native_tests(argc, argv, &root, 1, checked);
}
