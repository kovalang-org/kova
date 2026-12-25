// The I/O backend of this build on Windows: one thread per task.
#ifdef KOVA_INTERNAL_IO_EPOLL
#error "KOVA_INTERNAL_IO_EPOLL requires x86-64 or arm64 Linux (LP64)"
#endif

struct kova_stop;

// Each task has a thread, which the disk may hold up.
static uint8_t kova_disk_job(void (*run)(void *), void *data, const struct kova_stop *stop, const char *at) {
    (void)stop, (void)at;
    run(data);
    return 0;
}
