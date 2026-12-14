// The table's unit test (c_header.zig): what c-abi.md says c.h may hold beside library includes.
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

typedef uint32_t my_u32;
typedef my_u32 my_id;               // typedef chain my_id -> my_u32 -> uint32_t -> unsigned int
typedef int (*my_cmp)(const void *, const void *);
typedef void my_cb(void *ctx, int status);

struct flags {
    unsigned a : 3;
    unsigned b : 5;
    int c;
    unsigned long long d : 40;
    char e;
};

union value {
    int64_t i;
    double f;
    void *p;
};

struct node {
    struct node *next;
    my_cmp cmp;
    my_cb *done;
    union { int tag; float weight; };   // anonymous member
    struct { short x, y; } pos;         // named field of anonymous type
    char name[13];
    _Alignas(16) uint8_t blob[3];
    double tail[];
};

enum color { RED, GREEN = 5, BLUE, NEG = -3, BIG = 0x7fffffff };
enum : unsigned char { SMALL_A = 1, SMALL_B = 255 };

#define MY_INT 42
#define MY_NEG (-7)
#define MY_HEX 0xFFFFFFFFu
#define MY_ULL 18446744073709551615ULL
#define MY_SHIFT (1 << 12 | MY_INT)
#define MY_CHAR 'x'
#define MY_STR "hello\tworld\n"
#define MY_CAT "a" "b"
#define MY_FLOAT 1.5f
#define MY_DOUBLE 6.02214076e23
#define MY_PTR ((void *)0)
#define MY_FN(x) ((x) + 1)
#define MY_EMPTY
#define MY_TYPE unsigned long
#define MY_ENUMREF BLUE
#define MY_SIZEOF sizeof(struct node)
#define MY_CALL my_add(1, 2)

int my_add(int a, int b);
int my_printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void my_sort(void *base, size_t n, size_t size, my_cmp cmp);
static inline int my_twice(int x) { return 2 * x; }
static inline my_cmp my_pick(const my_cmp a, int (*b)(int), const char *const c) { return a; }
static inline int (*my_picked(void))(int) { return 0; }
int my_late(int x);
int my_late(int x) { return x; }
static inline uint64_t my_errno_like(void) { return MY_HEX; }
extern int my_global;
extern const int my_read_only;
extern char *my_names[2];
extern int (*my_hook)(int);
int my_vprintf(const char *fmt, va_list ap);
extern int my_stat64(const char *path) __asm__("my_stat_v2");
#define MY_UNNAMED 3
typedef int word __attribute__((mode(__word__)));
typedef unsigned int byte __attribute__((__mode__(__QI__)));
typedef float v4f __attribute__((vector_size(16)));
struct vec { char c; v4f v; };
// Aligned to 16 by their own attribute, a member's record, a member's typedef; packed.
struct own16 { int64_t a, b; } __attribute__((aligned(16)));
struct held16 { struct own16 x; };
typedef int64_t i64a16 __attribute__((aligned(16)));
struct typed16 { i64a16 a; int64_t b; };
struct __attribute__((packed, aligned(16))) packed16 { int64_t a, b; };
long double my_ld(void);
char my_char(void);
typedef struct { int quot; int rem; } my_div_t;
my_div_t my_div(int a, int b);
struct grid { char name[4]; short cells[2][3]; };
// `const` read through a typedef of what is pointed to, and a `const` on a typedef of a
// pointer, which is the pointer's, not what it points to.
typedef const char const_text;
unsigned long text_len(const_text *p);
struct handle_s;
typedef struct handle_s *handle;
int handle_peek(const handle h);
// A wrapper spells a struct by its tag, an unnamed one by its typedef, a pointer to one as is.
static inline struct grid my_grid(struct grid g, const struct node *n, my_div_t d) { return g; }
// Definitions with a symbol of their own: the side file makes each weak (`Table.symbols`).
int my_counter;
extern int my_shared;
int my_shared = 1;
// None: an inline one, and one a first declaration makes static.
inline int my_c99(int x) { return x; }
static int my_local(void);
int my_local(void) { return 0; }
// A variable by its asm label's symbol, and one a first declaration makes static: no symbol.
extern int my_errno __asm__("my_errno_v2");
static int my_hidden;
extern int my_hidden;
// Field macros, a field of a struct with no name of its own reached through one, and types
// with no row of the first table held in a struct.
#define node_x pos.x
#define node_text name
struct held {
    long double ld;
    __int128 big;
    _Complex double z;
    v4f v;
    _Atomic int count;
};
