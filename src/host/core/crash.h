// ---- the compiler's own crash ----

// What it says, once a process. What catches a crash is the system's (`kovac_host_catch_crashes`).
#include <errno.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

static char crash_line[512];
static size_t crash_line_len;
// 0, 1 while a thread writes the line, 2 once it has.
static _Atomic int crash_told;

static size_t crash_put(char *out, size_t at, size_t room, const char *text) {
    while (*text != 0 && at < room) out[at++] = *text++;
    return at;
}

// A release's files are mapped (`image/storage.kova`): one cut short while `kova` runs faults so.
static const char changed_install[] =
    "This is no bug if the files of this Kova install changed while it ran: put each version in a new directory.\n";

// Says once a process that it crashed and where to report it, then `what` happened, at `addr`
// where the processor raised it, and `hint`. In a signal handler: only async-signal-safe calls.
static void crash_tell(const char *what, const void *addr, const char *hint) {
    int none = 0;
    if (!atomic_compare_exchange_strong(&crash_told, &none, 1)) {
        // Another thread's crash must not end the process before the line is out. Bounded, as
        // the line may be stuck on a full pipe.
        for (int i = 0; i < 100 && atomic_load(&crash_told) == 1; i++) kovac_host_crash_pause();
        return;
    }
    char out[sizeof crash_line + 64 + sizeof changed_install];
    memcpy(out, crash_line, crash_line_len);
    size_t at = crash_line_len;
    if (what != NULL) {
        at = crash_put(out, at, sizeof out, what);
        if (addr != NULL) {
            char hex[2 * sizeof(uintptr_t) + 1];
            char *digit = hex + sizeof hex - 1;
            *digit = 0;
            for (uintptr_t rest = (uintptr_t)addr; rest != 0; rest >>= 4) *--digit = "0123456789abcdef"[rest & 15];
            at = crash_put(out, at, sizeof out, " at address 0x");
            at = crash_put(out, at, sizeof out, digit);
        }
        at = crash_put(out, at, sizeof out, "\n");
        if (hint != NULL) at = crash_put(out, at, sizeof out, hint);
    }
    kovac_host_write_stderr((const uint8_t *)out, at);
    atomic_store(&crash_told, 2);
}

static void crash_panic(void) {
    const int saved = errno;
    crash_tell(NULL, NULL, NULL);
    errno = saved;
}

static void (**panic_hook(void))(void) {
    const struct stack_hooks *hooks = kovac_host_hooks();
    const uintptr_t start = (uintptr_t)hooks, end = (uintptr_t)kovac_host_hooks_end();
    return end >= start + sizeof *hooks ? hooks->panic_first : NULL;
}

void kovac_host_tell_crashes(const uint8_t *line, size_t line_len) {
    if (line_len > sizeof crash_line) line_len = sizeof crash_line;
    memcpy(crash_line, line, line_len);
    crash_line_len = line_len;
    void (**first)(void) = panic_hook();
    if (first != NULL) *first = crash_panic;
    kovac_host_catch_crashes();
}
