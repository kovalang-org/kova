#include <stddef.h>
#include <unistd.h>
extern void *__libc_malloc(size_t);
extern void __libc_free(void *);
extern void *__libc_realloc(void *, size_t);
// Only the probe allocation uses an offset pointer; libc cannot free it directly.
static _Thread_local void *tagged;
enum { prefix_len = 40171, finished_len = prefix_len + 1 };
static _Thread_local void *builder;
static _Thread_local size_t builder_cap;
// A plain interpolation reserves the finished string; a formatted one starts with the prefix.
static int builder_starts(const void *p, size_t size) {
    return p == NULL && (size == prefix_len + 1 || size == finished_len + 1) && builder == NULL;
}
static void *track_builder(void *next, size_t size, int first) {
    if (next != NULL) {
        builder = next;
        builder_cap = size;
        if (first && size == finished_len + 1) (void)write(2, "builder reserved\n", 17);
        else if (first) (void)write(2, "builder allocated\n", 18);
        else (void)write(2, "builder grew\n", 13);
    }
    return next;
}
void *realloc(void *p, size_t size) {
    const int first = builder_starts(p, size);
    const int grow = p != NULL && p == builder;
    void *next = __libc_realloc(p, size);
    return first || grow ? track_builder(next, size, first) : next;
}
void *malloc(size_t size) {
    if (size == 48829 && tagged == NULL) {
        unsigned char *raw = __libc_malloc(size + 32);
        if (!raw) return NULL;
        tagged = raw + 32;
        return tagged;
    }
    if (builder_starts(NULL, size)) return track_builder(__libc_malloc(size), size, 1);
    return __libc_malloc(size);
}
void free(void *p) {
    if (p != NULL && p == tagged) {
        tagged = NULL;
        p = (unsigned char *)p - 32;
        (void)write(2, "paired free\n", 12);
    }
    if (p != NULL && p == builder) {
        const unsigned char *text = p;
        if (builder_cap > finished_len && text[finished_len - 1] == '!' && text[finished_len] == 0)
            (void)write(2, "builder terminated\n", 19);
        builder = NULL;
        (void)write(2, "builder freed\n", 14);
    }
    __libc_free(p);
}
