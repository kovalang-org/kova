// ---- the scope ----
// What a console asks of its programs, each in a thread that Windows starts in them: Ctrl-C and Ctrl-Break reach the
// children too, which are in the same console.

// The first request, by its signal's number elsewhere; 0 for none; UINT32_MAX once forgotten.
static _Atomic uint32_t kova_host_asked;
// Scopes open: one within another leaves the requests to the outermost.
static int kova_host_scopes;
#define KOVA_HOST_FORGOTTEN UINT32_MAX
// Set by a request until it is forgotten, for whoever waits meanwhile (`kova_host_ready`). NULL before the first scope.
static HANDLE _Atomic kova_host_asked_event;
// A program can handle the first Ctrl-C itself. A second request, or closing the console, stops the whole job.
static HANDLE _Atomic kova_host_force_event;

static BOOL WINAPI kova_host_on_event(DWORD event) {
    uint32_t none = 0;
    const uint32_t sig = event == CTRL_C_EVENT ? 2 : event == CTRL_BREAK_EVENT ? 15 : 1;
    const bool first = atomic_compare_exchange_strong(&kova_host_asked, &none, sig);
    if (none == KOVA_HOST_FORGOTTEN) return TRUE;
    if (!first || sig == 1) (void)SetEvent(atomic_load(&kova_host_force_event));
    (void)SetEvent(atomic_load(&kova_host_asked_event));
    // Windows ends the process as this returns for a console that closes: the work under way has until then, some seconds.
    if (sig == 1) Sleep(INFINITE);
    return TRUE;
}

// The console's modes, which are its own and not a process's: a child that is ended, or crashes, with the keyboard raw leaves
// it so for the shell. An output's go with it.
static const DWORD kova_host_streams[] = {STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE};
static struct {
    HANDLE of; // NULL: no console's
    DWORD mode;
} kova_host_modes[3];

static void kova_host_modes_keep(void) {
    for (int i = 0; i < 3; i++) {
        const HANDLE h = GetStdHandle(kova_host_streams[i]);
        kova_host_modes[i].of = GetConsoleMode(h, &kova_host_modes[i].mode) ? h : NULL;
    }
}

static void kova_host_modes_restore(void) {
    for (int i = 0; i < 3; i++) {
        DWORD now;
        const HANDLE h = kova_host_modes[i].of;
        if (h != NULL && GetConsoleMode(h, &now) && now != kova_host_modes[i].mode) (void)SetConsoleMode(h, kova_host_modes[i].mode);
    }
}

// A function, not `SetConsoleCtrlHandler(NULL, TRUE)`, which every child would inherit.
void kova_host_scope_begin(void) {
    if (kova_host_scopes++ != 0) return;
    kova_host_modes_keep();
    if (atomic_load(&kova_host_asked_event) == NULL) atomic_store(&kova_host_asked_event, CreateEventW(NULL, TRUE, FALSE, NULL));
    if (atomic_load(&kova_host_force_event) == NULL) atomic_store(&kova_host_force_event, CreateEventW(NULL, TRUE, FALSE, NULL));
    (void)SetConsoleCtrlHandler(kova_host_on_event, TRUE);
}

int32_t kova_host_scope_end(void) {
    if (--kova_host_scopes != 0) return 0;
    kova_host_modes_restore();
    (void)SetConsoleCtrlHandler(kova_host_on_event, FALSE);
    const uint32_t sig = atomic_exchange(&kova_host_asked, 0);
    (void)ResetEvent(atomic_load(&kova_host_asked_event));
    (void)ResetEvent(atomic_load(&kova_host_force_event));
    return sig == KOVA_HOST_FORGOTTEN ? 0 : (int32_t)sig;
}

// No request is passed on, so no child has a slot.
int32_t kova_host_track(int32_t pid) {
    (void)pid;
    return -1;
}

bool kova_host_interrupted(void) {
    const uint32_t sig = atomic_load(&kova_host_asked);
    return sig != 0 && sig != KOVA_HOST_FORGOTTEN;
}

void kova_host_forget(void) {
    atomic_store(&kova_host_asked, KOVA_HOST_FORGOTTEN);
    (void)ResetEvent(atomic_load(&kova_host_asked_event));
}

// The code Windows itself gives a program that Ctrl-C ended, whichever request it was: shells know it.
void kova_host_raise(int32_t sig) {
    (void)sig;
    kova_host_exit((int32_t)STATUS_CONTROL_C_EXIT);
}
