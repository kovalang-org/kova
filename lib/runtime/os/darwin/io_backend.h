// The I/O backend of this build on macOS: one thread per task. The epoll backend is Linux's;
// automatic selection (`KOVA_INTERNAL_IO_AUTO`) picks threads here.
#ifdef KOVA_INTERNAL_IO_EPOLL
#error "KOVA_INTERNAL_IO_EPOLL requires x86-64 or arm64 Linux (LP64)"
#endif

// No native helpers, Linux's for the epoll backend (`os/linux/io_native.h`): a task's thread
// makes its own calls.
static inline __attribute__((unused)) bool kova_io_native_active(void) {
    return false;
}
