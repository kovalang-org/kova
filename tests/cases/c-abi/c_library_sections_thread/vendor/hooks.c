// A linker set, as plugin registries and test frameworks write them: each entry a variable in
// section `hooks_set`, which no code names, walked from `__start_hooks_set` to
// `__stop_hooks_set`, the bounds the ELF linkers give it. Mach-O names a section by its segment
// too, and its linkers give the bounds as `section$start$SEGMENT$SECTION`; AddressSanitizer
// there pads a variable of a section of its own with a redzone, which the walk would read, so an
// entry is left out of its instrumentation. And a constructor, which runs before `main`.
#include <stdint.h>

#include "../c.h"

#ifdef _WIN32
// COFF sorts the pieces after the dollar sign. Keep each marker and the entries between them.
#define HOOK __attribute__((used, section("hooks$m")))
__attribute__((used, section("hooks$a"))) const int32_t hooks_first = 0;
__attribute__((used, section("hooks$z"))) const int32_t hooks_last = 0;
#define __start_hooks_set (&hooks_first + 1)
#define __stop_hooks_set (&hooks_last)
#elif defined(__APPLE__)
#define HOOKS_SET "__DATA,hooks_set"
#define HOOK __attribute__((used, no_sanitize("address"), section(HOOKS_SET)))
extern const int32_t __start_hooks_set[] __asm("section$start$__DATA$hooks_set");
extern const int32_t __stop_hooks_set[] __asm("section$end$__DATA$hooks_set");
#else
#define HOOKS_SET "hooks_set"
#define HOOK __attribute__((used, section(HOOKS_SET)))
extern const int32_t __start_hooks_set[], __stop_hooks_set[];
#endif

HOOK static const int32_t first = 5;
HOOK static const int32_t second = 6;

int32_t hooks_set_sum(void) {
    int32_t sum = 0;
    for (const int32_t *p = __start_hooks_set; p < __stop_hooks_set; p++) sum += *p;
    return sum;
}

static int32_t started;

__attribute__((constructor)) static void start(void) {
    started = 42;
}

int32_t hooks_started(void) {
    return started;
}
