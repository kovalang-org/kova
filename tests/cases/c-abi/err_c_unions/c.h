// The package's unions and structs, each with what the language reaches in C only.
#include <stdint.h>
#include <sys/socket.h>
#include <sys/stat.h>

union number {
    int64_t i;
    double d;
    int32_t *p;
};

struct __attribute__((packed)) header {
    uint8_t tag;
    uint32_t len;
};

struct flagword {
    unsigned ready : 1;
    unsigned level : 3;
    int32_t count;
    long double weight;
    volatile int32_t ticks;
};

// A macro that isn't a field path, and a field macro beside a struct of another layout,
// declared before it, whose field C can no longer name.
struct list {
    int32_t items[4];
};
#define first_item items[0]
struct plain_action {
    int32_t handler_id;
};
struct action {
    union {
        int32_t handler_id;
        int64_t mask;
    } u_;
};
#define handler_id u_.handler_id

// C fills it from any of its members' types.
typedef union __attribute__((transparent_union)) {
    const struct sockaddr *any;
    const int32_t *raw;
} addr_arg;
int addr_take(int fd, addr_arg a);

// An array in a packed struct: its items off their alignment too.
struct __attribute__((packed)) samples {
    uint8_t tag;
    uint32_t vals[3];
};
void samples_fill(uint32_t *v);

// An array of structs over another struct: an item's field shares a byte with one of `q`'s.
struct pair {
    uint8_t a, b;
};
struct quad {
    uint8_t w, x, y, z;
};
union over {
    struct pair ps[2];
    struct quad q;
};

// Members that go by several names: macros, a macro of a macro, and members with no name.
struct named {
    int32_t arr[2];
    union {
        int64_t whole;
        int32_t half[2];
    };
    struct {
        union {
            struct {
                int32_t left[2];
                int32_t right[2];
            };
            int64_t wide;
        };
    };
};
#define m_arr arr
#define mm_arr m_arr
#define m_half half
#define mm_half m_half
#define m_wide wide
struct level {
    int32_t low;
};
struct tank {
    double ratio;
    int32_t code;
    struct level deep;
};
struct plant {
    uint8_t tag;
    struct tank nest;
};
#define m_gone nest.deep.gone
