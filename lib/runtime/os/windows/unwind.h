// Walks a thread's stack on x86-64 Windows, a frame at a time, by the unwind tables Windows' own
// unwinder reads: every function that has a frame has a row there, the compiler's, C's and a DLL's.
//
// It reads the tables and the stack, takes no lock of the runtime's and allocates nothing, so a fault's
// handler walks too, and a copy of a walk is a walk from the same place. Windows reads a frame where
// the registers and the row say it is, and checks nothing. So each frame's whole extent is checked here
// first: a register that a wild write has spoiled ends the walk.

#ifdef KOVA_SYS_UNWINDS

// The head of a function's unwind information, and the operations of its codes.
struct kova_unwind_info {
    uint8_t version_flags, prologue, codes, frame;
    struct {
        uint8_t at, op_info;
    } code[];
};
enum { KOVA_UNWIND_PUSH, KOVA_UNWIND_ALLOC_LARGE, KOVA_UNWIND_ALLOC_SMALL, KOVA_UNWIND_SET_FRAME, KOVA_UNWIND_SAVE,
       KOVA_UNWIND_SAVE_FAR, KOVA_UNWIND_EPILOGUE, KOVA_UNWIND_SPARE, KOVA_UNWIND_SAVE_XMM, KOVA_UNWIND_SAVE_XMM_FAR,
       KOVA_UNWIND_MACHINE_FRAME };

static uint32_t kova_unwind_slots(const struct kova_unwind_info *u, size_t i, int n) {
    uint32_t value = 0;
    memcpy(&value, &u->code[i + 1], (size_t)n * sizeof u->code[0]);
    return value;
}

// Whether all that Windows reads to leave the function of `row`, stopped at `rip`, is on the stack, from
// `rsp` up: its registers' saved values and its return address.
static bool kova_walk_frame_fits(const struct kova_sys_walk *w, uint64_t image, const RUNTIME_FUNCTION *row) {
    size_t reads = 8, saved = 0; // the return address, and up to where registers are saved
    uint64_t base = w->rsp;
    // How far into the prologue it is; a part chained to another has none of its own, nor has the other then.
    uint64_t in = w->rip - (image + row->BeginAddress);
    for (int parts = 0; parts < 32; parts++) {
        // A row may also name another in place of its own information.
        if (row->UnwindData & 1) {
            row = (const RUNTIME_FUNCTION *)(uintptr_t)(image + (row->UnwindData & ~(DWORD)1));
            continue;
        }
        const struct kova_unwind_info *u = (const void *)(uintptr_t)(image + row->UnwindData);
        const bool chained = (u->version_flags >> 3 & UNW_FLAG_CHAININFO) != 0;
        if (chained) in = UINT64_MAX;
        bool framed = false;
        for (size_t i = 0; i < u->codes;) {
            const int op = u->code[i].op_info & 15, info = u->code[i].op_info >> 4;
            const bool ran = in >= u->code[i].at;
            size_t slots = 1, needs = 0;
            switch (op) {
            case KOVA_UNWIND_PUSH:
                reads += ran ? 8 : 0;
                break;
            case KOVA_UNWIND_ALLOC_SMALL:
                reads += ran ? (size_t)info * 8 + 8 : 0;
                break;
            case KOVA_UNWIND_ALLOC_LARGE:
                slots = info == 0 ? 2 : 3;
                reads += ran ? (info == 0 ? (size_t)kova_unwind_slots(u, i, 1) * 8 : kova_unwind_slots(u, i, 2)) : 0;
                break;
            case KOVA_UNWIND_SET_FRAME:
                framed = ran;
                if (ran) reads = 8; // the stack is taken from the register: what was made after it doesn't count
                break;
            case KOVA_UNWIND_SAVE:
                slots = 2;
                needs = (size_t)kova_unwind_slots(u, i, 1) * 8 + 8;
                break;
            case KOVA_UNWIND_SAVE_FAR:
                slots = 3;
                needs = (size_t)kova_unwind_slots(u, i, 2) + 8;
                break;
            case KOVA_UNWIND_SAVE_XMM:
                slots = 2;
                needs = (size_t)kova_unwind_slots(u, i, 1) * 16 + 16;
                break;
            case KOVA_UNWIND_SAVE_XMM_FAR:
                slots = 3;
                needs = (size_t)kova_unwind_slots(u, i, 2) + 16;
                break;
            case KOVA_UNWIND_EPILOGUE:
                break;
            case KOVA_UNWIND_MACHINE_FRAME:
                reads += ran ? 40 + 8 * (size_t)info : 0;
                break;
            default:
                return false;
            }
            if (ran && needs > saved) saved = needs;
            i += slots;
        }
        // Its registers were saved below a frame register, which only its prologue's end can be trusted to have set.
        if ((u->frame & 15) != 0 && (framed || in >= u->prologue)) {
            const uint64_t of[16] = {[3] = w->rbx, [5] = w->rbp, [6] = w->rsi, [7] = w->rdi,
                                     [12] = w->r12, [13] = w->r13, [14] = w->r14, [15] = w->r15};
            base = of[u->frame & 15] - (uint64_t)(u->frame >> 4) * 16;
        }
        if (!chained) {
            if (reads < saved) reads = saved;
            return base >= w->rsp && base % 8 == 0 && base <= w->hi && reads <= w->hi - base;
        }
        row = (const void *)&u->code[(u->codes + 1u) & ~1u];
    }
    return false;
}

// Goes on to the caller's frame. False at the end: the thread's first frame, or one whose caller can't
// be right.
static bool kova_walk_leave(struct kova_sys_walk *w) {
    if (w->rsp % 8 != 0 || w->rsp >= w->hi) return false;
    DWORD64 image, frame;
    void *data;
    // The address looked up is the one a call returns to, not one less, as Windows' unwinder does it:
    // Clang puts an instruction after a call that ends a function, and Kova's object writer refuses
    // a call that returns past its row.
    RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(w->rip, &image, NULL);
    const bool leaf = w->leaf;
    w->leaf = false;
    if (row == NULL) {
        // A function that made a call has a frame, so one without a row is code nobody described. Where a fault stopped
        // the thread it has made none, and its return address is on top of the stack: or it is no function, but
        // what a call went astray to.
        if (!leaf) return false;
        w->rip = *(const uint64_t *)(uintptr_t)w->rsp;
        w->rsp += 8;
        return w->rip != 0;
    }
    if (!kova_walk_frame_fits(w, image, row)) return false;
    CONTEXT at;
    at.ContextFlags = CONTEXT_CONTROL | CONTEXT_INTEGER;
    at.Rip = w->rip, at.Rsp = w->rsp, at.Rbx = w->rbx, at.Rbp = w->rbp, at.Rsi = w->rsi, at.Rdi = w->rdi;
    at.R12 = w->r12, at.R13 = w->r13, at.R14 = w->r14, at.R15 = w->r15;
    // Follows a row chained to another itself, as that of a body's cold part is to the body's.
    RtlVirtualUnwind(UNW_FLAG_NHANDLER, image, w->rip, row, &at, &data, &frame, NULL);
    if (at.Rip == 0 || at.Rsp <= w->rsp || at.Rsp > w->hi) return false;
    w->rip = at.Rip, w->rsp = at.Rsp, w->rbx = at.Rbx, w->rbp = at.Rbp, w->rsi = at.Rsi, w->rdi = at.Rdi;
    w->r12 = at.R12, w->r13 = at.R13, w->r14 = at.R14, w->r15 = at.R15;
    return true;
}

static void kova_walk_from(struct kova_sys_walk *w, const CONTEXT *at) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    *w = (struct kova_sys_walk){.rip = at->Rip, .rsp = at->Rsp, .rbx = at->Rbx, .rbp = at->Rbp, .rsi = at->Rsi, .rdi = at->Rdi,
                                .r12 = at->R12, .r13 = at->R13, .r14 = at->R14, .r15 = at->R15, .hi = hi};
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
