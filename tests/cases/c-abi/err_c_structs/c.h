// The package's structs, each with what the language has no form for yet, and libc's (unions,
// bit-fields and packed structs: `tests/cases/c-abi/c_unions`, `tests/cases/c-abi/err_c_unions`).
#include <stdbool.h>
#include <stdint.h>
#include <sys/stat.h>
#include <time.h>

struct point {
    int32_t x;
    int32_t y;
};
struct point point_add(struct point a, struct point b);

struct node {
    struct node *next;
    void (*on_drop)(void *);
    int32_t value;
    bool live;
};

#include <stdio.h>
// An array of `bool`s C may have left at 2.
struct flagset {
    bool all[2];
    int n;
};

// A pointer field C writes, and one it reads; a typedef a number on glibc and a pointer on
// musl and macOS.
#include <pthread.h>
void node_link(struct node *n, struct node *next);
int32_t node_value(const struct node *n);
// A typedef of a pointer, which `indirect` holds no more than it does a number.
typedef int32_t *count_ref;
