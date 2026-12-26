// A thread of its own for a deep check, and the bounds of a stack.

// What the system keeps of a stack's low end: the room a fault's handler runs in, which the runtime asks for on each of its
// threads (64 KiB at the most), the guard page above it and the last page. Left out of every stack's bounds.
#define KOVA_HOST_STACK_KEPT ((size_t)72 << 10)

static bool stack_bounds(void) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    if (hi - lo <= KOVA_HOST_STACK_KEPT) return false;
    native_stack = (struct stack_bounds){lo + KOVA_HOST_STACK_KEPT, hi};
    return true;
}

static DWORD WINAPI kovac_host_stack_run(void *arg) {
    (void)run_on_stack(arg);
    return 0;
}

int32_t kovac_host_fresh_stack(kovac_host_resume resume, void *state, const void *options, void *result) {
    struct stack_call call = {resume, state, options, result, KOVA_HOST_STACK_KEPT, 0};
    const HANDLE thread = CreateThread(NULL, FRESH_STACK_SIZE, kovac_host_stack_run, &call, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (thread == NULL) return kovac_host_errno_last();
    // The borrowed frames live until it ends.
    if (WaitForSingleObject(thread, INFINITE) != WAIT_OBJECT_0) abort();
    CloseHandle(thread);
    return call.error;
}
