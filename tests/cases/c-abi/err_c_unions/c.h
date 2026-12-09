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
