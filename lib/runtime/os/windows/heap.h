// A DLL must unload even if its callers live on. Use the UCRT heap throughout: no private
// heap to start or tear down under the loader lock, no thread callbacks or abandoned arenas.
// All blocks, including ordinary ones, have to work with the same free.
#ifdef KOVA_LIBRARY
// Leave room for the UCRT's alignment padding and bookkeeping. An oversized request
// must fail like an allocation, not reach the host's invalid parameter handler.
static inline void *kova_dll_allocate(size_t n, size_t alignment) {
    return n > PTRDIFF_MAX ? NULL : _aligned_malloc(n, alignment);
}

static inline void *kova_dll_resize(void *p, size_t n, size_t alignment) {
    return n > PTRDIFF_MAX ? NULL : _aligned_realloc(p, n, alignment);
}

static inline void *kova_dll_zeroed(size_t n, size_t size) {
    return size != 0 && n > PTRDIFF_MAX / size ? NULL : _aligned_recalloc(NULL, n, size, 16);
}

#define malloc(n) kova_dll_allocate((n), 16)
#define calloc(n, size) kova_dll_zeroed((n), (size))
#define realloc(p, n) kova_dll_resize((p), (n), 16)
#define free(p) _aligned_free(p)
#define kova_heap_grow(p, n, alignment) kova_dll_resize((p), (n), (alignment))
#else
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
#pragma GCC poison _aligned_malloc _aligned_free _msize _expand _recalloc
#endif

// The C library's calls that hand back a block of its heap for the caller to free, which `free`
// here would give to a different allocator: a use doesn't compile. `_getcwd` and `_fullpath` are such too without a
// buffer, and are called with one alone.
#pragma GCC poison strdup wcsdup _strdup _wcsdup _dupenv_s _wdupenv_s _tempnam _wtempnam
