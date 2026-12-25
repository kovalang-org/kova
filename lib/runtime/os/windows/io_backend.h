// The I/O backend of this build on Windows: one thread per task.
#ifdef KOVA_INTERNAL_IO_EPOLL
#error "KOVA_INTERNAL_IO_EPOLL requires x86-64 or arm64 Linux (LP64)"
#endif
