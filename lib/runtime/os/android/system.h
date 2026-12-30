// Use the thread backend even with automatic selection. The epoll watchdog needs
// pthread_cancel, which Bionic doesn't have.
#ifdef KOVA_INTERNAL_IO_EPOLL
#error "Android requires the thread backend"
#endif

// Don't probe pidfd syscalls: an app's filter can kill the process instead of
// returning ENOSYS. Use waitpid and the private nonblocking pipe reader (Bionic
// only exports preadv2 from API 33).
#define KOVA_SYS_PRIVATE_PIPE 1
#define KOVA_SYS_FORK_EXEC 1
