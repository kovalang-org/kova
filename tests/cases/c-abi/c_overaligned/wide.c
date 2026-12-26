#include "c.h"

static const struct wide32 global32 = {17};
static struct wide64 global64;

const struct wide32 *wide_global32(void) { return &global32; }
const struct wide64 *wide_global64(void) { global64.n = 19; return &global64; }

// Inspect the real address, not an alignment fact the compiler assumes of its type.
static __attribute__((noinline)) bool aligned(const void *p, uintptr_t mask) {
    uintptr_t address = (uintptr_t)p;
    __asm__("" : "+r"(address));
    return (address & mask) == 0;
}

bool wide_check32(const struct wide32 *value, uint64_t n) {
    return aligned(value, 31) && value->n == n;
}

bool wide_check64(const struct wide64 *value, uint64_t n) {
    return aligned(value, 63) && value->n == n;
}

struct wide32 wide_step32(struct wide32 a) {
    return (struct wide32){aligned(&a, 31) ? a.n + 1 : 0};
}

struct wide64 wide_step(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e,
                        uint64_t f, uint64_t g, struct wide32 x, struct wide64 y, uint64_t tail) {
    if (!aligned(&x, 31) || !aligned(&y, 63)) return (struct wide64){0};
    return (struct wide64){a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + x.n + y.n + tail};
}

wide_fn wide_get(void) { return wide_step; }

static _Thread_local uintptr_t inbound_frame;

#ifdef _WIN32
#include <windows.h>
// Windows walks unwind tables, not a frame pointer chain. Reach the caller of wide_inbound.
bool wide_backtrace(void) {
    void *frames[32];
    USHORT count = CaptureStackBackTrace(0, 32, frames, NULL);
    for (USHORT i = 0; i < count; i++)
        if ((uintptr_t)frames[i] == inbound_frame) return true;
    return false;
}
#elif defined(__wasm__)
// Its frames hold no address of the caller's.
bool wide_backtrace(void) { return true; }
#else
__attribute__((noinline)) bool wide_backtrace(void) {
    uintptr_t frame = (uintptr_t)__builtin_frame_address(0);
    while (frame < inbound_frame && inbound_frame - frame < 1024 * 1024) {
        const uintptr_t *link = (const uintptr_t *)frame;
        if (link[0] <= frame || link[0] > inbound_frame || (link[0] & 7) != 0 || link[1] == 0)
            return false;
        frame = link[0];
    }
    return frame == inbound_frame;
}
#endif

uint64_t wide_inbound(wide_fn big, small_wide_fn small) {
    struct wide32 x = small((struct wide32){10});
    if (x.n != 11) return 0;
#ifdef _WIN32
    inbound_frame = (uintptr_t)__builtin_return_address(0);
#else
    inbound_frame = (uintptr_t)__builtin_frame_address(0);
#endif
    struct wide64 y = big(1, 2, 3, 4, 5, 6, 7, x, (struct wide64){12}, 13);
    inbound_frame = 0;
    return y.n;
}

struct wide_page wide_step_page(struct wide_page a) {
    return (struct wide_page){aligned(&a, 8191) ? a.n + 1 : 0};
}

bool wide_check_page(const struct wide_page *value, uint64_t n) {
    return aligned(value, 8191) && value->n == n;
}
