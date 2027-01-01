// The checking heap's view of the runtime (`checked_heap.h`), included after the prelude, whose
// locks it takes, and the trace, whose panic state it reads.

// Under it the heap calls the C library's heap and the system's memory, never the runtime, so
// whoever holds it goes on to release it:
// - A C constructor may take it before `main`, and a thread as it starts or ends, in a destructor
//   of its thread-locals too: a zeroed word needs no set-up, and nothing ends it.
// - A fork takes it first (`kova_sys_at_fork`), so the child's heap is whole and its lock free.
// - A signal's handler that allocates while its own thread holds the lock waits for ever, as in a
//   C library's `malloc`, and so does one that forks then. The fault's handler never takes it
//   (`kova_heap_fault`).
// The allocator never queues wakes and can run inside a flush, so unlock without flushing.
static struct kova_word_lock kova_heap_lock = KOVA_WORD_LOCK_INIT;

static void kova_heap_lock_take(void) {
    kova_word_lock_take(&kova_heap_lock);
}

static void kova_heap_lock_release(void) {
    kova_word_unlock(&kova_heap_lock, kova_state_here());
}

// The work that goes on once a job's owner may know it ended, under the heap's lock, and what the
// last of it gives the end's check.
static size_t kova_heap_finishing;
static struct kova_baton kova_heap_finished;

static void kova_heap_finish_begin(void) {
    if (!kova_heap_on) return;
    kova_heap_lock_take();
    kova_heap_finishing++;
    kova_heap_lock_release();
}

static void kova_heap_finish_end(void) {
    if (!kova_heap_on) return;
    kova_heap_lock_take();
    const bool last = --kova_heap_finishing == 0;
    kova_heap_lock_release();
    if (last) kova_baton_give(&kova_heap_finished);
}

// With the lock held, as it is again on return.
static void kova_heap_finish_wait(void) {
    while (kova_heap_finishing != 0) {
        kova_heap_lock_release();
        kova_baton_take(&kova_heap_finished);
        kova_heap_lock_take();
    }
}

// The line the program is at: the innermost frame's in a development build.
static const char *kova_heap_line(void) {
#ifdef KOVA_TRACE
    const char *at = kova_trace_line_now();
    if (at != NULL) return at;
#endif
    return kova_caller;
}

// Use the same panic note as regular panics, but no stdio or locks in a signal handler.
__attribute__((noreturn)) static void kova_heap_signal_panic(const char *reason) {
    kova_panic_begin();
    const struct kova_sys_part text = kova_diag_text(reason);
    kova_panic_note(text);
    kova_tty_put_back();
    kova_panic_line(text, kova_heap_line());
    kova_sys_abort();
}
