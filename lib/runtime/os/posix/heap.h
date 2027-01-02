// The runtime's own blocks use bundled mimalloc under hidden `kova__mi_*` names.
// C keeps the process's allocator. Each side frees only what it allocated.
#ifndef KOVA_POSIX_HEAP_H
#define KOVA_POSIX_HEAP_H

#include <dirent.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

void *kova__mi_malloc(size_t n);
void *kova__mi_calloc(size_t n, size_t size);
void *kova__mi_realloc(void *p, size_t n);
void kova__mi_free(void *p);
int kova__mi_posix_memalign(void **p, size_t alignment, size_t n);
size_t kova__mi_usable_size(const void *p);
bool kova__mi_fresh_zero(void *p);

#define KOVA_SYS_OWN_HEAP 1
#define malloc(n) kova__mi_malloc(n)
#define calloc(n, size) kova__mi_calloc((n), (size))
#define realloc(p, n) kova__mi_realloc((p), (n))
#define free(p) kova__mi_free(p)
#define posix_memalign(p, alignment, n) kova__mi_posix_memalign((p), (alignment), (n))
// The C library's calls that hand back a block of its heap for the caller to free, which `free`
// here would give to mimalloc: a use doesn't compile. `realpath` with no buffer is one too; the
// checking heap's wrapper takes the path through a buffer (`os/posix/checked_heap.h`), and `getcwd` is
// called with a buffer alone. Their headers come first, so the declarations there aren't uses.
#pragma GCC poison strdup strndup wcsdup getline getdelim asprintf vasprintf scandir open_memstream tempnam
#pragma GCC poison aligned_alloc reallocarray valloc

#endif
