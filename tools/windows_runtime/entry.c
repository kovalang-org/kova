// A stand-in for the runtime on x86-64 Windows, which Kova has none of yet: what the Windows lane's first Kova program
// (`tools/windows_program`) needs of it, and no more. It has one thread, no I/O but printing, no heap of its own and no
// handler for a fault. `lib/runtime/os/windows/` replaces the whole file, with the exports the real runtime marks
// itself. What stays is `unwind.h`, the walk a trace makes, and `kova_trace_next_call`'s way of using it.
//
// Text, numbers, a panic's line and the PC table's reader are the runtime's own, from `core/`. So a change there or in
// `os/sys.h` can stop this from compiling or linking: give what the error names the least that is true here, or a trap.
#define KOVA_INTERFACE_ONLY 1
#define KOVA_RT __attribute__((unused)) static
#define KOVA_SYS_PC_START __start_kova_pc
#define KOVA_SYS_PC_STOP __stop_kova_pc
#define KOVA_SYS_PC_LABEL(at)
// The one thread needs no storage of its own, so the program needs no thread-local section either.
#define _Thread_local

#include "unwind.h"

// What `core/` still names of POSIX's, in functions that nothing here calls.
#define _SC_PAGESIZE 0
#define PTHREAD_CREATE_DETACHED 0
typedef int pid_t;
typedef int pthread_t, pthread_attr_t;
int pthread_attr_init(pthread_attr_t *), pthread_attr_setstacksize(pthread_attr_t *, size_t);
int pthread_attr_setdetachstate(pthread_attr_t *, int);
long sysconf(int);

// These are entries as `core/` defines them, but private here and without the entries' convention: the exports below
// take their names.
#define kova_start kova_core_start
#define kova_panic kova_core_panic
#define kova_os_string_append kova_core_string_append
#include "arch/x86_64/find_byte.h"
#include "os/sys.h"
#include "core/diagnostic.h"
#include "core/find.h"
#include "arch/x86_64/teddy.h"
#include "core/teddy.h"
#include "arch/x86_64/fault.h"
#include "core/core.h"
#include "core/text.h"
#include "core/unicode_tables.h"
#include "core/graphemes.h"
#include "core/fmt.h"
#include "core/floats.h"
#ifdef KOVA_TRACE
// Its trace walks frame pointers; the one below takes its place, and only its reader of the PC table and its printing
// are used.
#define kova_trace kova_trace_by_frame_pointer
#include "core/trace.h"
#undef kova_trace
#endif
#undef kova_start
#undef kova_panic
#undef kova_os_string_append

int _fltused; // C that uses floating point names it

// ── What the system gives `core/` ───────────────────────────────────────────────────────────────────────────────────

__declspec(noreturn) static void start(int argc);

static bool write_all(DWORD stream, const void *bytes, size_t n) {
    for (DWORD wrote; n != 0; n -= wrote, bytes = (const char *)bytes + wrote)
        if (!WriteFile(GetStdHandle(stream), bytes, n < 1 << 30 ? (DWORD)n : 1 << 30, &wrote, NULL) || wrote == 0) return false;
    return true;
}

KOVA_SYS bool kova_sys_stderr(struct kova_sys_part *parts, size_t n, uint64_t *until) {
    (void)until;
    for (size_t i = 0; i < n; i++)
        if (!write_all(STD_ERROR_HANDLE, parts[i].p, parts[i].n)) return false;
    return true;
}

// Whether the walk from here reaches the program's entry, through every frame of Kova and C between. A release build has
// no trace that would show it.
static bool walk_reaches_start(void) {
    DWORD64 image;
    const RUNTIME_FUNCTION *entry = RtlLookupFunctionEntry((uintptr_t)start, &image, NULL);
    struct kova_walk w;
    kova_walk_start(&w);
    while (entry != NULL && kova_walk_next(&w))
        if (RtlLookupFunctionEntry(w.at.Rip, &image, NULL) == entry) return true;
    return false;
}

__attribute__((noreturn)) KOVA_SYS void kova_sys_abort(void) {
    static const char lost[] = "the walk from the panic lost its way before the program's entry\n";
    if (!walk_reaches_start()) write_all(STD_ERROR_HANDLE, lost, sizeof lost - 1);
    // The code that a call of `abort()` ends with, without its error report.
    TerminateProcess(GetCurrentProcess(), (UINT)STATUS_STACK_BUFFER_OVERRUN);
    __builtin_trap();
}

// For another thread, and for a test process: there is neither.
KOVA_SYS void kova_sys_address_wait(uint32_t *word, uint32_t expected) { (void)word, (void)expected, __builtin_trap(); }
KOVA_SYS void kova_sys_note(const char *path, const char *text) { (void)path, (void)text, __builtin_trap(); }

KOVA_SYS void kova_tty_put_back(void) {}

// ── A panic's trace ─────────────────────────────────────────────────────────────────────────────────────────────────

#ifdef KOVA_TRACE
// The next frame of Kova's the walk meets, and the line of the call it is in. Any other's code, as C's, the runtime's own
// or a DLL's, has no row in the PC table and is passed through. False at the frame that `main`'s or a task's caller made.
static bool kova_trace_next_call(struct kova_walk *w, const struct kova_pc *pc, struct kova_trace_line *line) {
    while (kova_walk_next(w)) {
        const struct kova_pc_func *f = kova_pc_row(pc, w->at.Rip);
        if (f == NULL) continue;
        if (f->flags & KOVA_PC_STOP) return false;
        const struct kova_pc_call *call = kova_pc_call(f, (uint32_t)(w->at.Rip - (uintptr_t)kova_pc_field(&f->code)));
        if (call == NULL) continue;
        const struct kova_pc_info *info = kova_pc_field(&f->info);
        *line = (struct kova_trace_line){kova_pc_field(&info->name), kova_pc_field(&call->at), 1};
        return true;
    }
    return false;
}

// Every frame on a line of its own. `core/trace.h`'s also counts `std`'s, joins equal ones and shortens a long trace.
static void kova_trace(struct kova_diag *d, const char *at) {
    const struct kova_pc pc = kova_pc_table();
    struct kova_walk first, w;
    struct kova_trace_line line;
    size_t width = 0;
    kova_walk_start(&first);
    for (w = first; kova_trace_next_call(&w, &pc, &line);)
        if (line.fn != NULL && strlen(line.fn) > width) width = strlen(line.fn);
    // The call that panics has no line in the table: the panic brings it.
    for (w = first; kova_trace_next_call(&w, &pc, &line); at = NULL)
        if (line.fn != NULL) kova_trace_frame(d, width, line.fn, at != NULL ? at : line.at, 1);
}
#endif

// ── What the program calls ──────────────────────────────────────────────────────────────────────────────────────────
// Kova calls its runtime by System V's convention on every x86-64 system.
#define ENTRY __attribute__((sysv_abi))

ENTRY __attribute__((noreturn)) void kova_panic(const char *reason, const char *at) { kova_core_panic(reason, at); }

ENTRY void kova_start(void) {}
ENTRY int kova_native_status(int status) { return status; }

ENTRY const kova_string *kova_native_argv(int argc, char **argv) {
    kova_string *items = kova_alloc(sizeof *items * (size_t)argc, "start-up");
    for (int i = 0; i < argc; i++) items[i] = (kova_string){(const uint8_t *)argv[i], strlen(argv[i]), 0};
    return items;
}
ENTRY void kova_free_alloc(void *p) { free(p); }

// Around each call from C: with no tasks there is no processor slot to take back.
ENTRY bool kova_native_c_enter(void) { return false; }
ENTRY void kova_native_c_leave(bool reentry) { (void)reentry; }

ENTRY void kova_native_text_put(kova_string *o, const void *p, size_t n) { kova_text_put(o, p, n); }
ENTRY void kova_native_fmt_i64(kova_string *o, int64_t v) { kova_fmt_i64(o, v); }
ENTRY void kova_native_fmt_f64(kova_string *o, double v) { kova_fmt_f64(o, v); }
ENTRY void kova_native_fmt_float(kova_string *o, double v, bool single, bool omit) { kova_fmt_float(o, v, single, omit); }
ENTRY void kova_os_string_append(kova_string *s, const uint8_t *bytes, size_t n, const char *at) { kova_core_string_append(s, bytes, n, at); }

// The program has the real `io`, and nothing that could stop it.
ENTRY bool kova_os_real(void *world, const char *at) { (void)at; return world == NULL; }
ENTRY uint8_t kova_os_stopped(void *stop, const char *at) {
    (void)at;
    if (stop != NULL) __builtin_trap();
    return 0;
}
ENTRY uint8_t kova_os_print_write(void *stop, bool to_stderr, const uint8_t *items, size_t count, const char *at) {
    (void)at;
    if (stop != NULL || !write_all(to_stderr ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE, items, count)) __builtin_trap();
    return 0;
}

// What it names and never reaches: a simulated `io`, and an error that leaves `main`, as printing gives none here.
#define NEVER(name) ENTRY void name(void) { __builtin_trap(); }
NEVER(kova_os_sim_write)
#ifdef KOVA_TRACE
NEVER(kova_error_trace_step)
NEVER(kova_error_trace_capture)
NEVER(kova_error_trace_stderr)
#else
NEVER(kova_native_text_stderr)
#endif

// ── The program's entry ─────────────────────────────────────────────────────────────────────────────────────────────

int main(int argc, char **argv); // Kova's

__attribute__((noinline)) __declspec(noreturn) static void start(int argc) {
    static char *argv[] = {"route", "alone", NULL};
    ExitProcess((UINT)main(argc, argv));
}

// Two, for one program run in two ways: the lane passes no arguments.
void run(void) { start(1); }
void run_with_an_argument(void) { start(2); }
