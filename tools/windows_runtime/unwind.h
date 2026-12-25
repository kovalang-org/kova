// Walks a thread's stack on x86-64 Windows, a frame at a time, by the unwind tables Windows' own
// unwinder reads: every function that has a frame has a row there, the compiler's, C's and a DLL's.
// The frame pointers of `core/trace.h`'s walk don't do here: C for Windows keeps none on x86-64 and
// uses `rbp` for data, so a chain of them ends at the first frame of C.
//
// It reads the tables and the stack, takes no lock of the runtime's and allocates nothing, and a copy
// of a walk is a walk from the same place. It knows nothing of Kova: whose code a frame is in is for
// the caller to look up.
//
// It starts at a call. A walk from where a fault stopped a thread begins with that thread's `CONTEXT`
// instead, and there alone a function with no row may be a leaf, whose return address is at `rsp`.
#include <stdbool.h>
#include <stdint.h>
#include <windows.h>

struct kova_walk {
    CONTEXT at; // a frame's registers; `Rip` is the address its call returns to
    uintptr_t hi; // the top of the stack
};

// Goes on to the caller's frame. False at the end: the thread's first frame, or one whose caller can't
// be right. It checks where a frame leads, not the frame before it is read: an overwritten `rbp` or
// one near the top of the stack can still fault here.
__attribute__((unused)) static bool kova_walk_next(struct kova_walk *w) {
    const uintptr_t sp = w->at.Rsp;
    DWORD64 image, frame;
    void *data;
    // The address looked up is the one a call returns to, not one less, as Windows' unwinder does it:
    // Clang puts an instruction after a call that ends a function, and Kova's object writer refuses
    // a call that returns past its row.
    RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(w->at.Rip, &image, NULL);
    // A function that made a call has a frame, so one without a row is code nobody described.
    if (row == NULL) return false;
    // Follows a row chained to another itself, as that of a body's cold part is to the body's.
    RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, w->at.Rip, row, &w->at, &data, &frame, NULL);
    return w->at.Rip != 0 && w->at.Rsp > sp && w->at.Rsp <= w->hi && w->at.Rsp % 8 == 0;
}

// A walk at the frame of the function that calls this, whose callers `kova_walk_next` then gives.
__attribute__((noinline, unused)) static void kova_walk_start(struct kova_walk *w) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    w->hi = hi;
    RtlCaptureContext(&w->at);
    // This frame ends as the function returns: out of it while it is there to read.
    (void)kova_walk_next(w);
}
