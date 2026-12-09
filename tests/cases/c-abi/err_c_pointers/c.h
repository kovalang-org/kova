// The C library's functions that take pointers, and two declared by hand that change two
// values, which nothing calls: the checks stop before the build.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <unistd.h>
void swap_ints(int *a, int *b);
void fill(char *buf, size_t n);
// A typedef of a pointer, and a function whose `const` is on the pointer, not on what it
// points to: C may change what the handle points to.
struct handle_s;
typedef struct handle_s *handle;
int handle_peek(const handle h);
void poke(char *const p);
// An incomplete struct is usable only behind a pointer. Unlike it, glibc's `FILE` has
// a complete definition and can be used as a value.
struct opaque_s;
typedef struct opaque_s opaque;
opaque *opaque_open(void);
int opaque_peek(opaque *o);
