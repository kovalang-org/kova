// Walks a thread's stack on x86-64 Windows, a frame at a time, by the unwind tables Windows' own
// unwinder reads: every function that has a frame has a row there, the compiler's, C's and a DLL's.
//
// It reads the tables and the stack, takes no lock of the runtime's and allocates nothing, so a fault's
// handler walks too, and a copy of a walk is a walk from the same place. It leaves a frame itself, not by
// `RtlVirtualUnwind`, which reads wherever the registers and the row send it, and takes the instructions at
// the address for the end of a function where they look like one: a register that a wild write has spoiled
// would fault there. Here each read is of the stack, between the walk's frame and the stack's top, or the walk ends.

#ifdef KOVA_SYS_UNWINDS

// The head of a function's unwind information, and its codes, each what an instruction of the prologue did, the last
// first: where the instruction ends, an operation, and a number that the operation gives a meaning.
struct kova_unwind_info {
    uint8_t version_flags, prologue, codes, frame;
    struct {
        uint8_t at, op_info;
    } code[];
};
enum { KOVA_UNWIND_PUSH, KOVA_UNWIND_ALLOC_LARGE, KOVA_UNWIND_ALLOC_SMALL, KOVA_UNWIND_SET_FRAME, KOVA_UNWIND_SAVE,
       KOVA_UNWIND_SAVE_FAR, KOVA_UNWIND_EPILOGUE, KOVA_UNWIND_SPARE, KOVA_UNWIND_SAVE_XMM, KOVA_UNWIND_SAVE_XMM_FAR,
       KOVA_UNWIND_MACHINE_FRAME };

// How many codes the one at `i` takes: a large number is in the next one or two.
static size_t kova_unwind_size(const struct kova_unwind_info *u, size_t i) {
    static const uint8_t sizes[16] = {1, 2, 1, 1, 2, 3, 1, 3, 2, 3, 1, 1, 1, 1, 1, 1};
    return sizes[u->code[i].op_info & 15] + (u->code[i].op_info == (1 << 4 | KOVA_UNWIND_ALLOC_LARGE));
}

static uint32_t kova_unwind_number(const struct kova_unwind_info *u, size_t i, size_t codes) {
    uint32_t value = 0;
    memcpy(&value, &u->code[i + 1], codes * sizeof u->code[0]);
    return value;
}

// The word at `at`, a part of the frame that `w` leaves; `ok` is false from one that can't be.
static uint64_t kova_walk_read(const struct kova_sys_walk *w, uint64_t at, bool *ok) {
    if (at % 8 == 0 && at >= w->rsp && at < w->hi && w->hi - at >= 8) return *(const uint64_t *)(uintptr_t)at;
    *ok = false;
    return 0;
}

// Leaves the function of `row`, stopped at `w->rip`, for its caller. No call returns into the end of a function, where
// its frame is half gone, and nothing faults there.
static bool kova_walk_unwind(struct kova_sys_walk *w, uint64_t image, const RUNTIME_FUNCTION *row) {
    uint64_t r[16] = {[3] = w->rbx, [4] = w->rsp, [5] = w->rbp, [6] = w->rsi, [7] = w->rdi,
                      [12] = w->r12, [13] = w->r13, [14] = w->r14, [15] = w->r15};
    uint64_t *const rsp = &r[4], rip = 0;
    bool ok = true, machine = false, chained = true;
    // How far into the prologue it is. A part chained to another runs once the other's prologue has.
    uint64_t in = w->rip - (image + row->BeginAddress);
    for (int parts = 0; chained && ok; parts++) {
        if (parts == 32) return false;
        // A row may also name another in place of its own information.
        if (row->UnwindData & 1) {
            row = (const RUNTIME_FUNCTION *)(uintptr_t)(image + (row->UnwindData & ~(DWORD)1));
            continue;
        }
        const struct kova_unwind_info *u = (const void *)(uintptr_t)(image + row->UnwindData);
        const int version = u->version_flags & 7, of = u->frame & 15;
        if (version != 1 && version != 2) return false;
        chained = (u->version_flags >> 3 & UNW_FLAG_CHAININFO) != 0;
        // Where its registers are saved from: the stack pointer, or the frame register once that is set.
        bool framed = of != 0 && (chained || in >= u->prologue);
        for (size_t i = 0; i < u->codes; i += kova_unwind_size(u, i))
            framed |= of != 0 && in >= u->code[i].at && (u->code[i].op_info & 15) == KOVA_UNWIND_SET_FRAME;
        const uint64_t base = framed ? r[of] - (uint64_t)(u->frame >> 4) * 16 : *rsp;
        for (size_t i = 0; i < u->codes; i += kova_unwind_size(u, i)) {
            const int op = u->code[i].op_info & 15, info = u->code[i].op_info >> 4;
            if (in < u->code[i].at) continue;
            switch (op) {
            case KOVA_UNWIND_PUSH:
                r[info] = kova_walk_read(w, *rsp, &ok);
                *rsp += 8;
                break;
            case KOVA_UNWIND_ALLOC_SMALL:
                *rsp += (uint64_t)info * 8 + 8;
                break;
            case KOVA_UNWIND_ALLOC_LARGE:
                *rsp += info == 0 ? (uint64_t)kova_unwind_number(u, i, 1) * 8 : kova_unwind_number(u, i, 2);
                break;
            case KOVA_UNWIND_SET_FRAME:
                *rsp = base;
                break;
            case KOVA_UNWIND_SAVE:
                r[info] = kova_walk_read(w, base + (uint64_t)kova_unwind_number(u, i, 1) * 8, &ok);
                break;
            case KOVA_UNWIND_SAVE_FAR:
                r[info] = kova_walk_read(w, base + kova_unwind_number(u, i, 2), &ok);
                break;
            case KOVA_UNWIND_EPILOGUE:
            case KOVA_UNWIND_SAVE_XMM:
            case KOVA_UNWIND_SAVE_XMM_FAR:
                break;
            case KOVA_UNWIND_MACHINE_FRAME: // the processor's or a system call's: it holds both, after an error code
                rip = kova_walk_read(w, *rsp + 8 * (uint64_t)info, &ok);
                *rsp = kova_walk_read(w, *rsp + 8 * (uint64_t)info + 24, &ok);
                machine = true;
                break;
            default:
                return false;
            }
        }
        row = (const void *)&u->code[(u->codes + 1u) & ~1u];
        in = UINT64_MAX;
    }
    if (!machine) {
        rip = kova_walk_read(w, *rsp, &ok);
        *rsp += 8;
    }
    if (!ok || rip == 0 || *rsp <= w->rsp || *rsp > w->hi) return false;
    w->rip = rip, w->rsp = *rsp, w->rbx = r[3], w->rbp = r[5], w->rsi = r[6], w->rdi = r[7];
    w->r12 = r[12], w->r13 = r[13], w->r14 = r[14], w->r15 = r[15];
    w->leaf = machine; // what it interrupted may have no frame either
    return true;
}

// Goes on to the caller's frame. False at the end: the thread's first frame, or one whose caller can't
// be right.
static bool kova_walk_leave(struct kova_sys_walk *w) {
    DWORD64 image;
    // The address looked up is the one a call returns to, not one less, as Windows' unwinder does it:
    // Clang puts an instruction after a call that ends a function, and Kova's object writer refuses
    // a call that returns past its row.
    const RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(w->rip, &image, NULL);
    const bool leaf = w->leaf;
    w->leaf = false;
    if (row != NULL) return kova_walk_unwind(w, image, row);
    // A function that made a call has a frame, so one without a row is code nobody described. Where a fault stopped
    // the thread it has made none, and its return address is on top of the stack: or it is no function, but
    // what a call went astray to.
    bool ok = leaf;
    if (leaf) w->rip = kova_walk_read(w, w->rsp, &ok);
    w->rsp += 8;
    return ok && w->rip != 0;
}

static void kova_walk_from(struct kova_sys_walk *w, const CONTEXT *at) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    *w = (struct kova_sys_walk){.rip = at->Rip, .rsp = at->Rsp, .rbx = at->Rbx, .rbp = at->Rbp, .rsi = at->Rsi, .rdi = at->Rdi,
                                .r12 = at->R12, .r13 = at->R13, .r14 = at->R14, .r15 = at->R15, .hi = hi};
    // Above this frame every page of the stack is there; a walk only goes up.
    if (at->Rsp < kova_stack_pointer()) w->hi = 0;
}

__attribute__((noinline)) KOVA_SYS void kova_sys_walk_start(struct kova_sys_walk *w, const struct kova_sys_fault *fault) {
    if (fault != NULL) {
        kova_walk_from(w, fault->os);
        w->leaf = true;
        if (!kova_walk_leave(w)) w->rip = 0;
        return;
    }
    CONTEXT at;
    RtlCaptureContext(&at);
    kova_walk_from(w, &at);
    // This function's frame and its caller's end as each returns: out of both while they are there to read.
    if (!kova_walk_leave(w) || !kova_walk_leave(w)) w->rip = 0;
}

KOVA_SYS uintptr_t kova_sys_walk_next(struct kova_sys_walk *w, uintptr_t *frame) {
    if (w->rip == 0) return 0;
    const uintptr_t at = w->rip;
    *frame = w->rbp; // Kova's own code keeps its frame there
    if (!kova_walk_leave(w)) w->rip = 0;
    return at;
}

#endif
