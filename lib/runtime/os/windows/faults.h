// Faults and stack overflow (`os/sys.h`) on Windows: a vectored handler, which Windows calls on the thread that
// faulted, on its own stack, before anyone's `__try`. So it takes only what is the runtime's to report, by the fault's
// address as on every system, and passes on the rest: a library that handles faults of its own goes on doing so.
//
// An overflow needs room below it for the handler, which Windows keeps for a thread that asks
// (`SetThreadStackGuarantee`), as much as a trace or a line takes (`os/windows/threads.h`).

static void (*kova_fault_handler)(const struct kova_sys_fault *);

// Whether this thread has its thread-locals. One that Windows is still starting has none, and faults there when the system
// has no memory for its stack; one that it is ending has none left. Neither runs the runtime's code.
static bool kova_thread_locals(void) {
    // `ThreadLocalStoragePointer`, which the headers leave unnamed: the twelfth pointer, on every processor.
    return ((void *const *)NtCurrentTeb())[11] != NULL;
}

static LONG CALLBACK kova_fault_caught(EXCEPTION_POINTERS *caught) {
    const EXCEPTION_RECORD *e = caught->ExceptionRecord;
    const bool overflow = e->ExceptionCode == (DWORD)EXCEPTION_STACK_OVERFLOW;
    // An access violation without an address is a program's own (`RaiseException`).
    if (!overflow && (e->ExceptionCode != (DWORD)EXCEPTION_ACCESS_VIOLATION || e->NumberParameters < 2)) return EXCEPTION_CONTINUE_SEARCH;
    if (!kova_thread_locals()) { // the handler reads them
        // Windows ends the process for a thread that finds no memory as it starts, with a code of its own. While another thread
        // panics, most of all for want of memory, that is this process's end: the panic's own watch is such a thread.
        if (__atomic_load_n(&kova_panicking, __ATOMIC_RELAXED) != 0) Sleep(INFINITE);
        return EXCEPTION_CONTINUE_SEARCH;
    }
    // Not `errno`, which nothing here sets: the C library may allocate to find a thread's.
    const DWORD saved = GetLastError();
    const CONTEXT *at = caught->ContextRecord;
#if defined(__x86_64__)
    struct kova_sys_fault fault = {.ip = at->Rip, .sp = at->Rsp, .fp = at->Rbp, .os = at};
#else
    struct kova_sys_fault fault = {.ip = at->Pc, .sp = at->Sp, .fp = at->Fp, .link = at->Lr, .os = at};
#endif
    // Only of an access violation is the address documented to be there: an overflow is at the stack pointer or near it.
    fault.address = e->NumberParameters >= 2 ? e->ExceptionInformation[1] : fault.sp;
    // Windows calls it an overflow too where the stack has room and the system has no memory for its next page.
    if (overflow && kova_stack_top != 0) {
        const struct kova_stack stack = kova_sys_stack();
        if (fault.address - stack.lo < stack.size) kova_panic("out of memory", "a stack that has to grow");
    }
    kova_fault_handler(&fault);
    SetLastError(saved);
    return EXCEPTION_CONTINUE_SEARCH;
}

KOVA_SYS bool kova_sys_faults_thread(void) {
    const DWORD saved = GetLastError();
    ULONG room = 0;
    // A thread that has more keeps it.
    bool kept = SetThreadStackGuarantee(&room) && room >= KOVA_WINDOWS_HANDLER_ROOM;
    room = KOVA_WINDOWS_HANDLER_ROOM;
    if (!kept) kept = SetThreadStackGuarantee(&room);
    SetLastError(saved);
    return kept;
}

// A second start changes the handler alone: Windows would call it once for each time it was added.
KOVA_SYS void kova_sys_faults_start(void (*handler)(const struct kova_sys_fault *)) {
    const bool again = kova_fault_handler != NULL;
    kova_fault_handler = handler;
    (void)kova_sys_faults_thread();
    if (!again) (void)AddVectoredExceptionHandler(1, kova_fault_caught);
}
