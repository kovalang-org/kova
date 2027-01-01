// Start-up, faults and stack overflow (`os/sys.h`) as the POSIX systems share them: signals, and an
// alternate stack for each thread, so the handler runs on a stack that has overflowed. What only
// one OS has comes from `kova_sys_start_os` and `kova_sys_fault_registers`.

#include <signal.h>

// SIGALRM's disposition is either free to change (0), being changed by Stop.on
// (UINT64_MAX), or reserved until abort by a panic (its monotonic deadline in ms).
// A fault may interrupt the change itself: never wait for it.
_Static_assert(__atomic_always_lock_free(sizeof(uint64_t), 0), "panic deadline must be lock-free");
KOVA_STATE uint64_t kova_alarm_deadline;

// `SIGPIPE`'s handler, which does nothing: a write to a pipe its reader closed fails with
// `EPIPE` as it would with the signal ignored, and the stream write loop ends the program only
// for stdout. Caught rather than ignored, as Go's runtime does, because `exec` gives a caught
// signal back its default but keeps an ignored one: every child this program starts, by
// `std::process` or by C's `fork` and `exec`, `posix_spawn`, `system` or `popen`, gets the
// default, so `yes | head` run from here ends as from a shell.
static void kova_on_pipe(int sig) {
    (void)sig;
}

// Moving a file above stderr after open still lets a concurrent print reach it.
// Reserve gaps before starting threads. Reverse access preserves EBADF, and
// close-on-exec leaves the same gaps in a child. A library never calls kova_start.
KOVA_STATE bool kova_stdio_reserved[3];

static void kova_reserve_stdio(void) {
    for (int fd = 0; fd < 3; fd++) {
        if (fcntl(fd, F_GETFD) >= 0 || errno != EBADF) continue;
        const int access = fd == STDIN_FILENO ? O_WRONLY : O_RDONLY;
        int held;
        do held = open("/dev/null", O_CLOEXEC | O_NOCTTY | O_NONBLOCK | access);
        while (held < 0 && errno == EINTR);
        if (held < 0) {
            // A chroot can lack /dev/null. Keep the wrong end of a pipe instead.
            int ends[2];
            if (kova_sys_pipe(ends) != 0) return;
            held = ends[0];
            if (fd == STDIN_FILENO) {
                close(held);
                held = fcntl(ends[1], F_DUPFD_CLOEXEC, 0);
            }
            close(ends[1]);
        }
        if (held != fd) {
            if (held >= 0) close(held);
            return;
        }
        kova_stdio_reserved[fd] = true;
    }
}

// A write to a pipe its reader closed gives `EPIPE` instead (`kova_on_pipe`), unless whoever
// started the program ignored `SIGPIPE`, as `nohup`'s kin do: then it stays ignored, for the
// children too. `SIGCHLD` ignored by whoever started it, which would have the system take every
// child's end unread, is given back its default, so `std::process` reads how a child ended (Go's
// runtime catches it alike).
KOVA_SYS size_t kova_sys_start(bool testing) {
    const size_t stack = kova_sys_start_os(testing);
    kova_reserve_stdio(); // After macOS raises the open-file limit.
    struct sigaction pipe_action;
    if (sigaction(SIGPIPE, NULL, &pipe_action) == 0 && pipe_action.sa_handler != SIG_IGN) {
        memset(&pipe_action, 0, sizeof pipe_action);
        pipe_action.sa_handler = kova_on_pipe;
        pipe_action.sa_flags = SA_RESTART | SA_ONSTACK;
        sigemptyset(&pipe_action.sa_mask);
        sigaction(SIGPIPE, &pipe_action, NULL);
    }
    struct sigaction child;
    if (sigaction(SIGCHLD, NULL, &child) == 0 && child.sa_handler == SIG_IGN) signal(SIGCHLD, SIG_DFL);
    return stack;
}

// The main thread's alternate stack, touched only if a handler runs on it. Keeping these stacks
// out of thread-local storage avoids clearing that memory as a thread starts.
static char kova_alt_main[KOVA_SYS_ALT_STACK];

// Whether this thread has no alternate stack yet, as a sanitizer gives each.
__attribute__((unused)) static bool kova_alt_none(void) {
    stack_t now;
    return sigaltstack(NULL, &now) == 0 && (now.ss_flags & SS_DISABLE);
}

// Another thread's alternate stack is mapped as it first runs a task or lookup, and
// unmapped as it ends, by the destructor of its value of this key: a thread ends only when
// many others are idle, and a new one may start.
static pthread_key_t kova_alt_key;
static pthread_once_t kova_alt_once = PTHREAD_ONCE_INIT;
static bool kova_alt_keyed;

__attribute__((unused)) static void kova_alt_unmap(void *sp) {
    const stack_t off = {.ss_sp = NULL, .ss_size = 0, .ss_flags = SS_DISABLE};
    sigaltstack(&off, NULL);
    munmap(sp, KOVA_SYS_ALT_STACK);
}

__attribute__((unused)) static void kova_alt_key_make(void) {
    kova_alt_keyed = pthread_key_create(&kova_alt_key, kova_alt_unmap) == 0;
}

KOVA_SYS bool kova_sys_faults_thread(void) {
    if (!kova_alt_none()) return true;
    if (pthread_once(&kova_alt_once, kova_alt_key_make) != 0 || !kova_alt_keyed) return false;
    void *sp = mmap(NULL, KOVA_SYS_ALT_STACK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | KOVA_SYS_MAP_STACK, -1, 0);
    if (sp == MAP_FAILED) return false;
    const stack_t s = {.ss_sp = sp, .ss_size = KOVA_SYS_ALT_STACK, .ss_flags = 0};
    if (sigaltstack(&s, NULL) == 0 && pthread_setspecific(kova_alt_key, sp) == 0) return true;
    kova_alt_unmap(sp);
    return false;
}

// What `kova_sys_faults_start` was given, and what handled SIGSEGV and SIGBUS before it.
static void (*kova_fault_handler)(const struct kova_sys_fault *);
static struct sigaction kova_fault_old[2];

// A fault the handler returns from is given back to what handled it before, as the instruction
// runs again.
static void kova_fault_caught(int sig, siginfo_t *info, void *context) {
    struct kova_sys_fault fault = {.address = (uintptr_t)info->si_addr, .os = context};
    kova_sys_fault_registers(&fault);
    kova_fault_handler(&fault);
    sigaction(sig, &kova_fault_old[sig == SIGBUS], NULL);
}

KOVA_SYS void kova_sys_faults_start(void (*handler)(const struct kova_sys_fault *)) {
    kova_fault_handler = handler;
    if (kova_alt_none()) {
        const stack_t s = {.ss_sp = kova_alt_main, .ss_size = KOVA_SYS_ALT_STACK, .ss_flags = 0};
        sigaltstack(&s, NULL);
    }
    struct sigaction a;
    memset(&a, 0, sizeof a);
    a.sa_sigaction = kova_fault_caught;
    a.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&a.sa_mask);
    sigaction(SIGSEGV, &a, &kova_fault_old[0]);
    sigaction(SIGBUS, &a, &kova_fault_old[1]);
}
