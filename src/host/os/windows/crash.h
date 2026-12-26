// The faults a bug in the compiler ends it by, and `abort()`. The runtime's handler comes first: a stack overflow is a panic. This one
// is asked last, for what nobody handled, and leaves the end to Windows.
static LONG WINAPI kovac_host_unhandled(EXCEPTION_POINTERS *caught) {
    const EXCEPTION_RECORD *const e = caught->ExceptionRecord;
    const char *what = NULL, *hint = NULL;
    const void *addr = e->ExceptionAddress;
    switch (e->ExceptionCode) {
    case EXCEPTION_ACCESS_VIOLATION:
        what = "Segmentation fault";
        break;
    case EXCEPTION_IN_PAGE_ERROR:
        what = "Bus error";
        hint = changed_install;
        break;
    case EXCEPTION_ILLEGAL_INSTRUCTION:
    case EXCEPTION_PRIV_INSTRUCTION:
        what = "Illegal instruction";
        break;
    case EXCEPTION_INT_DIVIDE_BY_ZERO:
    case EXCEPTION_INT_OVERFLOW:
        what = "Arithmetic exception";
        break;
    case EXCEPTION_BREAKPOINT:
        what = "Trap";
        break;
    default:
        what = "Unhandled exception";
        break;
    }
    // Of a bad access, what it was to.
    if ((e->ExceptionCode == EXCEPTION_ACCESS_VIOLATION || e->ExceptionCode == EXCEPTION_IN_PAGE_ERROR) && e->NumberParameters >= 2)
        addr = (const void *)e->ExceptionInformation[1];
    crash_tell(what, addr, hint);
    return EXCEPTION_CONTINUE_SEARCH;
}

static void kovac_host_on_abort(int sig) {
    (void)sig;
    crash_tell("Aborted", NULL, NULL);
}

static void kovac_host_catch_crashes(void) {
    (void)SetUnhandledExceptionFilter(kovac_host_unhandled);
    (void)signal(SIGABRT, kovac_host_on_abort);
}

static void kovac_host_crash_pause(void) {
    Sleep(10);
}
