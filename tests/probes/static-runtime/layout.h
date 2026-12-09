// Borrow the runtime's C layouts and inline helpers. The assembly names
// resolve calls to shared entries in the archive, not to the test's
// private prelude copy.
#define KOVA_INTERNAL_IO_AUTO 1
#define KOVA_RT __attribute__((unused)) static
#include "runtime/prelude.h"
#ifdef KOVA_TRACE
#include "runtime/core/trace.h"
#endif

#define ENTRY(fn) extern __typeof__(kova_##fn) rt_##fn __asm__("kova_" #fn)
#define SITE "standin.kova:1:1"
#define TEXT(s) ((kova_string){(const uint8_t *)(s), sizeof(s) - 1, 0})

ENTRY(start);

// The task entries a compiled block calls (`object.c`): a group on a capability record whose
// first word is its world (NULL for real threads), a task's record holding a copy of its
// captures, and its run, which queues it. A stand-in compiled with `KOVA_TRACE` passes the
// development runtime's last argument to `prepare`, which the release runtime ignores.
extern struct kova_group *rt_core_group_open(void *cap, size_t limit, bool io, const char *at) __asm__("kova_core_group_open");
extern void *rt_native_task_prepare(struct kova_group *g, const void *captures, size_t size, const size_t *caps, size_t n,
                                    const char *at, size_t result_size, size_t error_tag, size_t alignment
#ifdef KOVA_TRACE
                                    , size_t tag_offset_plus_one
#endif
                                    ) __asm__("kova_native_task_prepare");
extern void rt_native_task_enqueue(struct kova_group *g, void *task, bool (*run)(void *, void *, const char *), const char *at,
                                   const void *site, void (*drop)(void *, const char *), void (*discard)(void *, const char *),
                                   void (*publish)(void *, void *, const char *), size_t publish_offset,
                                   size_t value_offset) __asm__("kova_native_task_enqueue");
extern struct kova_group *rt_native_group_wait(struct kova_group *g) __asm__("kova_native_group_wait");
extern void rt_native_group_close(struct kova_group *g) __asm__("kova_native_group_close");

// A task of `g` that runs `run` on a copy of the `size` bytes at `captures`; `run` gives
// whether it failed.
KOVA_FN void standin_spawn(struct kova_group *g, bool (*run)(void *, void *, const char *), const void *captures, size_t size) {
    // A traced task's site: its function's name and its line.
    static const char *const site[2] = {"standin", SITE};
    void *task = rt_native_task_prepare(g, captures, size, NULL, 0, SITE, 0, 0, 16
#ifdef KOVA_TRACE
                                        , 0
#endif
    );
    rt_native_task_enqueue(g, task, run, SITE, site, NULL, NULL, NULL, 0, 0);
}
