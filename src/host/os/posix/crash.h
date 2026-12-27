// The faults a bug in the compiler ends it by, and `abort()`, which libc calls on a corrupt heap.
static const struct {
    int sig;
    const char *what;
} crashes[] = {
    {SIGSEGV, "Segmentation fault"}, {SIGBUS, "Bus error"}, {SIGILL, "Illegal instruction"},
    {SIGFPE, "Arithmetic exception"}, {SIGTRAP, "Trap"}, {SIGABRT, "Aborted"},
};
#define CRASHES (sizeof crashes / sizeof crashes[0])
static struct sigaction crash_before[CRASHES];

static void kovac_host_raise_default(int32_t sig) {
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(sig, &dfl, NULL);
    raise(sig);
}

// The process ends as it would have with no handler, by the same signal: raised here, and taken
// as the handler returns. The instruction is not left to run again and fault, as nothing would if
// the signal was sent. A bad access goes first to what handled it before, the runtime's handler,
// which makes a stack overflow a panic and returns from any other.
static void crash_caught(int sig, siginfo_t *info, void *context) {
    const int saved = errno;
    size_t i = 0;
    while (i < CRASHES - 1 && crashes[i].sig != sig) i++;
    const void *addr = crash_sent(sig, info) || sig == SIGABRT ? NULL : info->si_addr;
    // Another process that aborts this one, as a watchdog does, found no bug in it.
    if (sig != SIGABRT || info->si_pid == getpid())
        crash_tell(crashes[i].what, addr, sig == SIGBUS && addr != NULL ? changed_install : NULL);
    const struct sigaction *before = &crash_before[i];
    if ((sig == SIGSEGV || sig == SIGBUS) && addr != NULL && (before->sa_flags & SA_SIGINFO) != 0)
        before->sa_sigaction(sig, info, context);
    kovac_host_raise_default(sig);
    errno = saved;
}

// Return to the failed write so the compiler can report EFBIG and remove staged files.
// Unlike SIG_IGN, a handler resets to the default on exec, including for `run` and `test`.
static void file_size_limit(int sig) {
    (void)sig;
}

static void kovac_host_catch_crashes(void) {
    struct sigaction caught;
    memset(&caught, 0, sizeof caught);
    caught.sa_sigaction = crash_caught;
    caught.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&caught.sa_mask);
    for (size_t i = 0; i < CRASHES; i++) sigaction(crashes[i].sig, &caught, &crash_before[i]);

    struct sigaction before;
    if (sigaction(SIGXFSZ, NULL, &before) == 0 && before.sa_handler == SIG_DFL) {
        caught.sa_handler = file_size_limit;
        caught.sa_flags = SA_RESTART;
        sigaction(SIGXFSZ, &caught, NULL);
    }
}

static void kovac_host_crash_pause(void) {
    poll(NULL, 0, 10);
}
