// Threads (`os/sys.h`) on Windows, by `CreateThread`.
//
// How one ends. `kova_thread_run` returns, and the thread is `ExitThread`'s: Windows takes the lock of its
// loader and calls each module that is loaded, on that thread, a program's callbacks in `.CRT$XL*`
// among them. There mimalloc takes back the thread's part of the heap, after the C library's
// own thread-local clean-up or before it: it serves a thread without one too. Then the thread's object is
// signalled, which is what a join waits for. So:
// - The runtime has nothing of its own to do in a callback: its last code on the thread ran before
//   `kova_thread_run` returned. Nor has the room set aside for an overflow, part of the stack.
// - A join in a `DllMain` waits for a thread that waits for the lock it holds. So a library that is unloaded has
//   no thread to join: each call joined its own.
// - As the process ends, by `ExitProcess`, the threads still running are stopped first, wherever they
//   are, and get no callback. The runtime's are idle then: no task outlives `main`.
//
// It needn't be the C library's `_beginthreadex`, which is for a C library linked into the program: the
// one in `ucrtbase.dll` sets a thread up as it first calls it, and hears of its end from the loader.

struct kova_thread_job {
    void *(*run)(void *);
    void *arg;
};

static DWORD WINAPI kova_thread_run(void *p) {
    const struct kova_thread_job job = *(struct kova_thread_job *)p;
    HeapFree(GetProcessHeap(), 0, p);
    job.run(job.arg);
    return 0;
}

// What the system keeps of a stack's lowest end that a program can't use: the room for the fault's
// handler (`kova_sys_faults_thread`), two pages where none was asked for, the guard page above it, and the last
// page, never touched.
//
// Windows commits the handler's room as a thread asks for it, so for each task that waits too: 64 KiB are half of what
// one costs, 16 KiB add 8 to what a thread has without. A trace takes that much; without one the handler writes a
// line, for which 8 KiB were enough.
#ifdef KOVA_TRACE
#define KOVA_WINDOWS_HANDLER_ROOM ((ULONG)64 << 10)
#else
#define KOVA_WINDOWS_HANDLER_ROOM ((ULONG)16 << 10)
#endif

// The room a thread asks for. Windows first writes the registers of the thread that faulted there, 1 to 3 KB of them on most
// processors, 11 on one with AMX, whether or not the thread uses it: whole pages of them come on top.
static ULONG kova_handler_room(void) {
    static ULONG room; // the same in every thread; under a hypervisor `cpuid` is slow
    ULONG r = __atomic_load_n(&room, __ATOMIC_RELAXED);
    if (r != 0) return r;
    r = KOVA_WINDOWS_HANDLER_ROOM + (kova_registers_size() & ~4095u);
    __atomic_store_n(&room, r, __ATOMIC_RELAXED);
    return r;
}

static size_t kova_stack_kept(ULONG room) {
    return (room != 0 ? room : 2 * 4096) + 2 * 4096;
}

// Reserved, not committed: a page counts against the system's limit from its first touch. The job is in a block of
// Windows' own heap, as the checking heap would count one of the runtime's.
KOVA_SYS kova_sys_error kova_sys_thread_launch(struct kova_sys_thread *id, size_t stack, void *(*run)(void *), void *arg) {
    struct kova_thread_job *job = HeapAlloc(GetProcessHeap(), 0, sizeof *job);
    if (job == NULL) return ERROR_NOT_ENOUGH_MEMORY;
    *job = (struct kova_thread_job){run, arg};
    const size_t reserve = stack == 0 ? 0 : stack + kova_stack_kept(kova_handler_room());
    const HANDLE made = CreateThread(NULL, reserve, kova_thread_run, job, STACK_SIZE_PARAM_IS_A_RESERVATION, NULL);
    if (made == NULL) {
        const kova_sys_error e = (kova_sys_error)GetLastError();
        HeapFree(GetProcessHeap(), 0, job);
        return e;
    }
    if (id != NULL) id->os = (uintptr_t)made;
    else CloseHandle(made);
    return 0;
}

KOVA_SYS kova_sys_error kova_sys_thread_join(const struct kova_sys_thread *id) {
    if (WaitForSingleObject((HANDLE)id->os, INFINITE) != WAIT_OBJECT_0) return (kova_sys_error)GetLastError();
    CloseHandle((HANDLE)id->os);
    return 0;
}

KOVA_SYS bool kova_sys_thread_try_join(const struct kova_sys_thread *id) {
    if (WaitForSingleObject((HANDLE)id->os, 0) != WAIT_OBJECT_0) return false;
    CloseHandle((HANDLE)id->os);
    return true;
}

// Of the thread's own group: Windows counts at most 64 CPUs in one.
KOVA_SYS size_t kova_sys_cpus(void) {
    const DWORD saved = GetLastError();
    GROUP_AFFINITY own;
    const bool known = GetThreadGroupAffinity(GetCurrentThread(), &own);
    SetLastError(saved);
    const int n = known ? __builtin_popcountll(own.Mask) : 0;
    return n > 0 ? (size_t)n : 1;
}

KOVA_SYS void kova_sys_at_fork(void (*before)(void), void (*after)(void)) {
    (void)before, (void)after;
}

KOVA_SYS void kova_sys_thread_name(const char *name) {
    wchar_t wide[16];
    if (kova_wide(name, wide, sizeof wide / sizeof *wide)) (void)SetThreadDescription(GetCurrentThread(), wide);
}

KOVA_SYS void kova_sys_yield(void) {
    (void)SwitchToThread();
}

// Windows gives the whole of what it reserved. A thread the runtime didn't start may have asked for no room.
KOVA_SYS struct kova_stack kova_sys_stack(void) {
    ULONG_PTR lo, hi;
    ULONG room = 0;
    GetCurrentThreadStackLimits(&lo, &hi);
    (void)SetThreadStackGuarantee(&room); // for 0 it changes nothing and says what there is
    lo += kova_stack_kept(room);
    return (struct kova_stack){lo, hi - lo};
}
