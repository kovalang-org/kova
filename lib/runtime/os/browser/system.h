// A page or a worker of a browser, on WebAssembly of 32 bits: one thread, no processes, no files, no network
// and no terminal. What the runtime asks of JavaScript, all of it here, and the names `core/` still takes from
// a system's own headers (`os/sys.h`).
//
// What crosses:
//
// From JavaScript, in the module "kova", each imported only by a program that reaches it:
//   write(stream, at, count)  text for the console: `count` bytes at `at`. `stream`: 1 standard output,
//                             2 standard error, 3 a panic's message, whose trace JavaScript adds (`trace.mjs`).
//                             JavaScript decodes each stream as one text, as a call may end inside a character,
//                             with U+FFFD for what isn't UTF-8, and cuts it into lines, whose rest it still has
//                             when the instance ends, however it does. A test that expects a panic first writes
//                             to stream 4 the path of the file that whoever runs it wants the panic's message in.
//   random(at, count)         `crypto.getRandomValues` over at most 65,536 bytes.
//   monotonic() f64           `performance.now()`: milliseconds, never less than before.
//   wall() f64                `Date.now()`: milliseconds since 1970.
//   call(arguments, given, module, function) u32   calls a function of `js.js` (`calls.mjs`).
//   suspend, turn, timer      tasks that wait: `tasks.mjs` has them, and calls what `os/browser/tasks.h` exports.
//   ended(call)               a call that the page waits for is over: `library.mjs` takes its result.
// From the module: `memory`, which only the runtime grows, and what the program exports. JavaScript reads the
// memory through a view made after its last call into the module, as a call may grow it, which leaves an older
// view empty. An address is an `i32` that JavaScript reads as unsigned (`at >>> 0`).
//
// Start-up (`kova_start`, `kova_start_hash`) comes before any other code of the program: in `main`'s own call, and
// for a library, whose exports are called one by one, in an export that JavaScript calls first. Never as the
// module's start function: that runs before JavaScript has the memory that `random` fills. Without it the hash
// seed is 0, which whoever picks a map's keys can count on.
//
// The program ends when a call into it throws anything: a panic traps, once its message is written, as do a bad
// address and a stack that overflows, and an error of a JavaScript function that the program called passes
// through it. Nothing in the module is dropped or put right then, so JavaScript lets no call in again.
#ifndef KOVA_BROWSER_SYSTEM_H
#define KOVA_BROWSER_SYSTEM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { KOVA_JS_OUTPUT = 1, KOVA_JS_ERROR = 2, KOVA_JS_PANIC = 3, KOVA_JS_NOTE = 4 };

#ifdef __EMSCRIPTEN__
// Beside C the four come from Emscripten's C library, so that what Kova and C print stands in one order, and
// a page gives both at one place (`Module.print`, `Module.printErr`).
#include <emscripten.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>

static void kova_js_write(int32_t stream, const void *at, size_t count) {
    const char *p = at;
    while (count != 0) {
        const ssize_t n = write(stream == KOVA_JS_OUTPUT ? 1 : 2, p, count);
        if (n <= 0) return;
        p += n;
        count -= (size_t)n;
    }
}

// The most one call gives is 256 bytes.
static void kova_js_random(void *at, size_t count) {
    char *p = at;
    for (; count > 256; p += 256, count -= 256)
        if (getentropy(p, 256) != 0) __builtin_trap();
    if (getentropy(p, count) != 0) __builtin_trap();
}

static double kova_js_monotonic(void) {
    return emscripten_get_now();
}

static double kova_js_wall(void) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return (double)now.tv_sec * 1e3 + (double)(now.tv_nsec / 1000000);
}

// Such a script writes a panic's message itself, in node, and only a test that expects one has what does.
extern void kova_js_note(const char *path, const void *text, size_t count);
static void (*kova_note)(const char *path, const void *text, size_t count);
#define KOVA_SYS_NOTE_AT(path) (kova_note = kova_js_note)
#define KOVA_JS(name) extern
#else
#define KOVA_JS(name) __attribute__((import_module("kova"), import_name(#name))) extern
KOVA_JS(write) void kova_js_write(int32_t stream, const void *at, size_t count);
KOVA_JS(random) void kova_js_random(void *at, size_t count);
KOVA_JS(monotonic) double kova_js_monotonic(void);
KOVA_JS(wall) double kova_js_wall(void);
#define KOVA_SYS_JS_START kova_sys_js_start
// Starts a call that the page waits for (`os/browser/tasks.h`).
static void kova_sys_js_start(void (*run)(void *), void *call, const char *at);
// `kova_sys_note` has no file to write to, and JavaScript gets a panic's message anyway.
#define KOVA_SYS_NOTE_AT(path) kova_js_write(KOVA_JS_NOTE, path, strlen(path))
#endif

KOVA_JS(call) uint32_t kova_js_call(const uint64_t *arguments, uint64_t *given, uint32_t module, uint32_t function);
#define KOVA_SYS_JS_CALL kova_js_call
#undef KOVA_JS
// Sets what the page may call inside an event (`os/browser/tasks.h`).
static void kova_sys_js_filter(uint32_t (*run)(uint32_t test, uint32_t event));
// Waits for `kova_page_came` with the address of `place`'s sixteen bytes, or for the stop (`os/browser/tasks.h`).
struct kova_stop;
static void kova_sys_js_wait(void *place, const struct kova_stop *stop, const char *at);

// The calls' stack is the engine's, out of a program's reach, so the runtime finds no frame: JavaScript makes the
// trace (`trace.mjs`).
#define KOVA_SYS_UNWINDS 1
struct kova_sys_walk {
    uint8_t none;
};

// No signal ever comes; `std::Signal`'s numbers are these.
#define KOVA_SYS_LINUX_SIGNALS 1

// A release build that checks its heap links the development runtime, and has no error traces.
#define KOVA_SYS_RELEASE_CHECKS_HEAP 1

// No disk, but a simulated one and `std::path` go by `/`.
#define KOVA_SYS_WINDOWS_PATHS 0

// `testing::World` is refused for a browser, whose programs would carry all of it for their `print`s.
#define KOVA_SYS_NO_WORLD 1

// A task that waits is suspended (`os/browser/tasks.h`), as is C beside it (`os/browser/emscripten.h`).
#define KOVA_TASKS_SUSPEND 1
#define KOVA_SYS_THREAD_NEVER_SLEEPS 1
// Of a task's stack, the part in linear memory, where a block that nothing has touched costs no more than its
// addresses; what the functions of Kova's leave free of it for C, whose largest here, a check of a P-256 signature,
// takes 40 KB; and what is little enough for `stack::is_low`, half of which is Kova's.
#define KOVA_PAGE_STACK ((size_t)256 << 10)
#define KOVA_PAGE_SPARE ((size_t)64 << 10)
#define KOVA_STACK_LOW ((size_t)128 << 10)

// No page can be protected, so the checking heap fills a freed block, and looks at it again later.
#define KOVA_SYS_CAN_DENY 0

#endif
