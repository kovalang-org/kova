// libc's unions and the fields its headers hide behind macros, and the package's own.
#include <netinet/in.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
// major() and minor(), which `struct version`'s fields are named as: sys/sysmacros.h on Linux,
// sys/types.h (through sys/stat.h) on macOS.
#ifdef __linux__
#include <sys/sysmacros.h>
#endif
#include <unistd.h>
// struct stat's modification time as Linux's C library names it; macOS's calls it st_mtimespec.
#ifdef __APPLE__
#define st_mtim st_mtimespec
#endif

// A macro that gives a struct's member another name.
struct both { int a; int b; };
struct holder { char tag; struct both kept; };
#define h_both kept

// Fields of members with no name, each with a macro for another name.
struct apart {
    struct { int32_t low[2]; int32_t high[2]; };
    union { int64_t whole; int32_t half[2]; };
};
#define m_high high
#define mm_high m_high
#define m_half half

// A union, each field at its first byte.
union number {
    int64_t i;
    double d;
    uint8_t bytes[8];
};
static inline union number number_of(int64_t i) {
    union number n;
    n.i = i;
    return n;
}
static inline void number_set(union number *n, double d) { n->d = d; }

// An event: a union of structs that each start with its type, as SDL's; C leaves 2 in `down`.
struct key_event {
    uint32_t type;
    bool down;
};
union event {
    uint32_t type;
    struct key_event key;
    uint8_t padding[16];
};
static inline void event_key(union event *e) {
    memset(e, 0, sizeof *e);
    e->key.type = 3;
    *(uint8_t *)&e->key.down = 2;
}

// Bit-fields beside fields the language has, and a `long double`: the struct is copied
// whole and passed by value, the bit-fields read in C.
struct flagword {
    unsigned ready : 1;
    unsigned level : 3;
    int32_t count;
    long double weight;
};
static inline struct flagword flagword_make(void) {
    struct flagword f;
    memset(&f, 0, sizeof f);
    f.ready = 1;
    f.level = 5;
    f.weight = 0.5L;
    return f;
}
static inline unsigned flagword_level(const struct flagword *f) { return f->level; }
static inline struct flagword flagword_bump(struct flagword f) {
    f.level += 1;
    f.count += 10;
    return f;
}

// Packed, as a wire format: `len` is off its alignment, here and in an array.
struct __attribute__((packed)) header {
    uint8_t tag;
    uint32_t len;
};
static inline void header_fill(uint32_t *len) { *len = 4096; }

// Members with no name, a union in a struct and a struct in a union.
struct shape {
    int32_t kind;
    union {
        int32_t side;
        float radius;
        struct {
            int16_t w, h;
        };
    };
};

// A field macro that ends in its own name, as glibc's `sa_handler`.
struct action {
    union {
        int32_t handler_id;
        int64_t mask;
    } u_;
};
#define handler_id u_.handler_id

// Field names that are function-like macros: `major(dev)` is one only before `(`.
struct version {
    int32_t major;
    int32_t minor;
};

// An array in a packed struct: its items off their alignment too.
struct __attribute__((packed)) samples {
    uint8_t tag;
    uint32_t vals[3];
};
static inline void samples_fill(uint32_t *v) {
    v[0] = 7;
    v[1] = 8;
    v[2] = 9;
}

// Packed, and aligned past its members: the array at its start lies on its alignment, and
// is changed where it lies; `len` is off its alignment.
struct __attribute__((packed, aligned(4))) frame {
    uint32_t vals[3];
    uint8_t tag;
    uint32_t len;
};

// Packed and aligned, with a bit-field across a unit of its type: the restatement is
// packed too, so a copy keeps it.
struct __attribute__((packed, aligned(8))) stamp {
    uint32_t x;
    uint8_t a;
    uint32_t b : 28;
};
static inline struct stamp stamp_make(void) {
    struct stamp s;
    memset(&s, 0, sizeof s);
    s.b = 0xABCDEF1;
    return s;
}
static inline uint32_t stamp_b(struct stamp s) { return s.b; }

// An array of structs over another member: the field of an item at index 1 shares a byte
// with the other member's last field.
struct pair { uint8_t a; uint8_t b; };
struct quad { uint8_t w; uint8_t x; uint8_t y; uint8_t z; };
union over { struct pair ps[2]; struct quad q; };

// A union of numbers off its alignment.
typedef union { uint32_t word; uint8_t bytes[4]; } payload;
struct __attribute__((packed)) wrapped { uint8_t tag; payload data; };
