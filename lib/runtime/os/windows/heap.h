// The runtime's own blocks use bundled mimalloc under `kova__mi_*` names, as `os/posix/heap.h` says of
// macOS. The program's C keeps the C library's heap. Each side frees only what it allocated.

void *kova__mi_malloc(size_t n);
void *kova__mi_calloc(size_t n, size_t size);
void *kova__mi_realloc(void *p, size_t n);
void *kova__mi_malloc_aligned(size_t n, size_t alignment);
void kova__mi_free(void *p);
size_t kova__mi_usable_size(const void *p);

#define KOVA_SYS_OWN_HEAP 1
#define malloc(n) kova__mi_malloc(n)
#define calloc(n, size) kova__mi_calloc((n), (size))
#define realloc(p, n) kova__mi_realloc((p), (n))
#define free(p) kova__mi_free(p)
// The C library's calls that hand back a block of its heap for the caller to free, which `free`
// here would give to mimalloc: a use doesn't compile. `_getcwd` and `_fullpath` are such too without a
// buffer, and are called with one alone.
#pragma GCC poison strdup wcsdup _strdup _wcsdup _dupenv_s _wdupenv_s _tempnam _wtempnam
#pragma GCC poison _aligned_malloc _aligned_free _msize _expand _recalloc
