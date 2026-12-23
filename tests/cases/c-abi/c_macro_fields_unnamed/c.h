#include <stdint.h>

// Each member of `struct parts` that is a struct with no name has a field that a macro names.
struct parts {
    struct { int32_t low; int32_t high; };
    union { int64_t whole; int32_t half[2]; };
    struct { int32_t first; } kept;
    struct { int32_t second; } items[2];
    struct { int32_t third; } *link;
    struct opaque *hidden;
    unsigned ready : 1;
    int32_t tail[];
};
#define p_high high
#define p_half half
#define p_first first
#define p_second second
#define p_third third
#define p_hidden hidden
#define p_ready ready
#define p_tail tail

// The C compiler refuses `gone` in what follows this header, and `kept_back` is no more a name.
struct plain { int32_t value; int32_t other; };
#define gone value
#pragma GCC poison gone
#define kept_back other
#undef kept_back
