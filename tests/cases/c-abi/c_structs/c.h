// libc's structs, and the package's own, whose functions `shapes.c` defines.
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
// struct stat's modification time as Linux's C library names it; macOS's calls it st_mtimespec.
#ifdef __APPLE__
#define st_mtim st_mtimespec
#endif

// Fields named as a reserved word, or a type's name, of the language.
struct words {
    int in;
    int match;
    uint32_t u32;
};

// By value, both ways: integers, and floats, which C passes in other registers.
struct point {
    int32_t x;
    int32_t y;
};
typedef struct {
    float w;
    double h;
} size2;
struct point point_add(struct point a, struct point b);
double size2_area(size2 s);
size2 size2_scaled(size2 s, double k);

// C may leave any byte in a `bool`.
struct flags {
    bool ready;
    uint8_t level;
};
void flags_set_raw(struct flags *f, uint8_t ready);

// Nested: an array of structs, and one of `char`s.
struct segment {
    struct point ends[2];
    char label[8];
};
int32_t segment_length2(const struct segment *s);

// A typedef of a pointer to one: `.zero()` of it is null.
typedef struct point *point_ref;
// The same of a struct whose fields only C knows.
typedef struct hidden *hidden_ref;

// Defined here, as `static inline`: called through the side file's wrapper, a struct by value
// both ways, and one through a pointer.
static inline struct timespec timespec_plus(struct timespec t, long ns) {
    t.tv_nsec += ns;
    t.tv_sec += t.tv_nsec / 1000000000;
    t.tv_nsec %= 1000000000;
    return t;
}
static inline long long stat_blocks_of(const struct stat *st, long long block) {
    return (st->st_size + block - 1) / block;
}

// Pointer fields: a list C links, read back field by field.
struct link {
    int32_t value;
    struct link *next;
    const char *name;
};
int32_t link_sum(const struct link *head);

// A record C hands back shorter than its struct, as `readdir`'s may be: only the fields
// before `rest` are there.
struct record {
    int32_t kind;
    bool live;
    char rest[64];
};
static inline struct record *record_short(void) {
    uint8_t *r = malloc(offsetof(struct record, rest)), two = 2; // bytes: no `struct record` fits
    memcpy(r + offsetof(struct record, kind), &(int32_t){7}, sizeof(int32_t));
    memcpy(r + offsetof(struct record, live), &two, 1);
    return (struct record *)r;
}

// A `bool` C left at 2, behind a pointer.
static inline bool *flag_two(void) {
    static uint8_t b = 2;
    return (bool *)&b;
}

// Arrays in a struct, and a struct C put off its alignment that holds a pointer.
struct parts { uint8_t left[4]; uint8_t right[4]; uint8_t last; };
struct cell { uint16_t count; struct cell *next; };
struct __attribute__((packed)) packet { uint8_t tag; struct cell cell; };
static inline uint8_t bump_byte(uint8_t *p) { return *p += 1; }
static inline uint8_t copy_byte(uint8_t *to, const uint8_t *from) { return *to = *from; }
static inline uint8_t add_both(uint8_t *a, uint8_t *b, uint8_t n) { *a += n; *b += n; return n; }

// A struct of numbers off its alignment, a function pointer in a struct, and a pointer to
// pointers.
struct pair { int32_t a; int64_t b; };
struct __attribute__((packed)) tagged { uint8_t tag; uint32_t len; struct pair in; };
typedef int32_t (*step_fn)(int32_t);
struct action { step_fn op; step_fn more[2]; };
static inline int32_t run_step(step_fn op, int32_t n) { return op ? op(n) : -1; }
static inline int32_t twice(int32_t n) { return 2 * n; }
static inline void add_ten(uint32_t *n) { *n += 10; }
static inline const uint8_t *const *names(void) {
    static const uint8_t seven = 7;
    static const uint8_t *const list[2] = { &seven, 0 };
    return list;
}
