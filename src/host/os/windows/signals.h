// ---- the scope ----
// What a console asks of its programs, each in a thread that Windows starts in them: Ctrl-C and Ctrl-Break reach the
// children too, which are in the same console.

// The first request, by its signal's number elsewhere; 0 for none; UINT32_MAX once forgotten.
static _Atomic uint32_t kova_host_asked;
// Scopes open: one within another leaves the requests to the outermost.
static int kova_host_scopes;
#define KOVA_HOST_FORGOTTEN UINT32_MAX

static BOOL WINAPI kova_host_on_event(DWORD event) {
    uint32_t none = 0;
    const uint32_t sig = event == CTRL_C_EVENT ? 2 : event == CTRL_BREAK_EVENT ? 15 : 1;
    (void)atomic_compare_exchange_strong(&kova_host_asked, &none, sig);
    // Windows ends the process as this returns for a console that closes: the work under way has until then, some seconds.
    if (sig == 1) Sleep(INFINITE);
    return TRUE;
}

// A function, not `SetConsoleCtrlHandler(NULL, TRUE)`, which every child would inherit.
void kova_host_scope_begin(void) {
    if (kova_host_scopes++ != 0) return;
    (void)SetConsoleCtrlHandler(kova_host_on_event, TRUE);
}

int32_t kova_host_scope_end(void) {
    if (--kova_host_scopes != 0) return 0;
    (void)SetConsoleCtrlHandler(kova_host_on_event, FALSE);
    const uint32_t sig = atomic_exchange(&kova_host_asked, 0);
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
}

// The code Windows itself gives a program that Ctrl-C ended, whichever request it was: shells know it.
void kova_host_raise(int32_t sig) {
    (void)sig;
    kova_host_exit((int32_t)STATUS_CONTROL_C_EXIT);
}
