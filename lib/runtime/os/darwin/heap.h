// macOS's heap for the runtime's own blocks: the bundled mimalloc, linked into the runtime under
// names of its own (`kova__mi_*`), hidden. `libSystem`'s `malloc` stays the process's: the C library,
// the program's C and every other library keep it, and nothing is interposed. Only the runtime's
// calls, which `object.c` makes through the C heap's names, reach mimalloc, so a block the C
// library allocates is never the runtime's to free, nor the other way round
// (`KOVA_SYS_OWN_HEAP`). Why: Kova allocates small blocks at a rate C code rarely does; on an
// M4 Pro the scoreboard's `trees` spent over half its time in `libSystem`'s allocator, and with
// mimalloc it takes 44% less CPU.
#ifndef KOVA_DARWIN_HEAP_H
#define KOVA_DARWIN_HEAP_H

#include <dirent.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void *kova__mi_malloc(size_t n);
void *kova__mi_calloc(size_t n, size_t size);
void *kova__mi_realloc(void *p, size_t n);
void kova__mi_free(void *p);
int kova__mi_posix_memalign(void **p, size_t alignment, size_t n);
size_t kova__mi_usable_size(const void *p);

#define KOVA_SYS_OWN_HEAP 1
#define malloc(n) kova__mi_malloc(n)
#define calloc(n, size) kova__mi_calloc((n), (size))
#define realloc(p, n) kova__mi_realloc((p), (n))
#define free(p) kova__mi_free(p)
#define posix_memalign(p, alignment, n) kova__mi_posix_memalign((p), (alignment), (n))
// The C library's calls that hand back a block of its heap for the caller to free, which `free`
// here would give to mimalloc: a use doesn't compile. `realpath` with no buffer is one too; the
// checking heap's wrapper takes the path through a buffer (`checked_heap.h`), and `getcwd` is
// called with a buffer alone. Their headers come first, so the declarations there aren't uses.
#pragma GCC poison strdup strndup getline getdelim asprintf vasprintf scandir open_memstream tempnam

#endif
