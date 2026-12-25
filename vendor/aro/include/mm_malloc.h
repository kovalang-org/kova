/* kova: the C compiler's <mm_malloc.h>, whose code is its own: only the declarations are read. */
#ifndef __KOVA_MM_MALLOC_H
#define __KOVA_MM_MALLOC_H

#include <stdlib.h>

static __inline__ void *_mm_malloc(size_t __size, size_t __align) { return 0; }
static __inline__ void _mm_free(void *__p) {}

#endif
