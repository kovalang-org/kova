// Walks a thread's stack on Windows, a frame at a time, by the unwind tables Windows' own
// unwinder reads: every function that has a frame has a row there, the compiler's, C's and a DLL's.
//
// It reads the tables and the stack, takes no lock of the runtime's and allocates nothing, so a fault's
// handler walks too, and a copy of a walk is a walk from the same place. It leaves a frame itself, not by
// `RtlVirtualUnwind`, which reads wherever the registers and the row send it, and takes the instructions at
// the address for the end of a function where they look like one: a register that a wild write has spoiled
// would fault there. Here each read is of the stack, between the walk's frame and the stack's top, or the walk ends.

#ifdef KOVA_SYS_UNWINDS

// The word at `at`, a part of the frame that `w` leaves; `ok` is false from one that can't be.
static uint64_t kova_walk_read(const struct kova_sys_walk *w, uint64_t at, bool *ok) {
    if (at % 8 == 0 && at >= w->sp && at < w->hi && w->hi - at >= 8) return *(const uint64_t *)(uintptr_t)at;
    *ok = false;
    return 0;
}

#if defined(__x86_64__)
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

// Leaves the function of `row`, stopped at `w->pc`, for its caller. No call returns into the end of a function, where
// its frame is half gone, and nothing faults there.
static bool kova_walk_unwind(struct kova_sys_walk *w, uint64_t image, const RUNTIME_FUNCTION *row) {
    uint64_t r[16] = {[3] = w->rbx, [4] = w->sp, [5] = w->fp, [6] = w->rsi, [7] = w->rdi,
                      [12] = w->r12, [13] = w->r13, [14] = w->r14, [15] = w->r15};
    uint64_t *const rsp = &r[4], rip = 0;
    bool ok = true, machine = false, chained = true;
    // How far into the prologue it is. A part chained to another runs once the other's prologue has.
    uint64_t in = w->pc - (image + row->BeginAddress);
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
    if (!ok || rip == 0 || *rsp <= w->sp || *rsp > w->hi) return false;
    w->pc = rip, w->sp = *rsp, w->rbx = r[3], w->fp = r[5], w->rsi = r[6], w->rdi = r[7];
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
    const RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(w->pc, &image, NULL);
    const bool leaf = w->leaf;
    w->leaf = false;
    if (row != NULL) return kova_walk_unwind(w, image, row);
    // A function that made a call has a frame, so one without a row is code nobody described. Where a fault stopped
    // the thread it has made none, and its return address is on top of the stack: or it is no function, but
    // what a call went astray to.
    bool ok = leaf;
    if (leaf) w->pc = kova_walk_read(w, w->sp, &ok);
    w->sp += 8;
    return ok && w->pc != 0;
}

static void kova_walk_from(struct kova_sys_walk *w, const CONTEXT *at) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    *w = (struct kova_sys_walk){.pc = at->Rip, .sp = at->Rsp, .rbx = at->Rbx, .fp = at->Rbp, .rsi = at->Rsi, .rdi = at->Rdi,
                                .r12 = at->R12, .r13 = at->R13, .r14 = at->R14, .r15 = at->R15, .hi = hi};
    // Above this frame every page of the stack is there; a walk only goes up.
    if (at->Rsp < kova_stack_pointer()) w->hi = 0;
}

#else
static unsigned kova_arm_code_size(unsigned op) {
    if (op == 0xe0) return 4;
    if (op == 0xe7) return 3;
    return (op >= 0xc0 && op < 0xe0) || op == 0xe2 ? 2 : 1;
}

// Count the instructions before end or end_c. A truncated code cannot
// describe an instruction, and must never advance the cursor past the row.
static unsigned kova_arm_count(const uint8_t *code, const uint8_t *end) {
    unsigned n = 0;
    while (code < end && *code != 0xe4 && *code != 0xe5) {
        unsigned size = kova_arm_code_size(*code);
        if (size > end - code) break;
        code += size;
        n++;
    }
    return n;
}

// The table belongs to the loaded module, as on x64. The first sequence
// undoes the body or a partial prologue. In an epilogue instead, start at
// its own sequence and skip the restores that have already executed.
static const uint8_t *kova_arm_codes(const uint32_t *p, uintptr_t in, const uint8_t **end) {
    // Only the row itself came from the system. Bound the variable-length
    // record it names to one readable mapping before following any index.
    size_t room = kova_readable_bytes((uintptr_t)p) / sizeof *p;
    if (!room) return NULL;
    room--;
    const uint32_t h = *p++;
    const unsigned length = h & 0x3ffff;
    if (in >= length || (h >> 18 & 3)) return NULL;
    unsigned scopes = h >> 22 & 31, words = h >> 27;
    if (scopes == 0 && words == 0) {
        if (!room) return NULL;
        room--;
        scopes = *p & 65535;
        words = *p++ >> 16 & 255;
    }
    const bool single = h & (1u << 21);
    if (!words || words + (single ? 0 : scopes) > room) return NULL;
    const uint8_t *code = (const uint8_t *)(p + (single ? 0 : scopes));
    *end = code + 4 * words;
    unsigned skip = 0;
    if (in < 4 * words) {
        const unsigned prologue = kova_arm_count(code, *end);
        if (in < prologue) skip = prologue - in;
    }
    if (!skip && (scopes || single)) {
        unsigned index = scopes, start = 0;
        if (!single) {
            // Last scope starting at or before the interrupted instruction.
            unsigned lo = 0, hi = scopes;
            while (lo < hi) {
                unsigned mid = (lo + hi) / 2;
                if ((p[mid] & 0x3ffff) <= in) lo = mid + 1;
                else hi = mid;
            }
            if (!lo) return code;
            index = p[lo - 1] >> 22;
            start = p[lo - 1] & 0x3ffff;
        }
        if (index >= 4 * words) return NULL;
        const unsigned restores = kova_arm_count(code + index, *end);
        if (single) {
            if (restores >= length) return NULL;
            start = length - restores - 1; // including the return or branch
        }
        if (in >= start && in - start <= restores) {
            code += index;
            skip = in - start;
        }
    }
    for (; skip; skip--) code += kova_arm_code_size(*code);
    return code;
}

// The canonical packed prologue saves integers (possibly including lr), then
// floats and home slots; it allocates locals last. A chained frame starts its
// locals with the frame record. Counts are in instructions, sizes in bytes.
struct kova_arm_packed {
    unsigned cr, ints, saved, locals, integer_ops, saves, prologue;
};

static struct kova_arm_packed kova_arm_packed(uint32_t data) {
    const unsigned cr = data >> 21 & 3, home = data >> 20 & 1, ints = data >> 16 & 15, floats = data >> 13 & 7;
    const unsigned saved = (ints + (cr == 1) + floats + (floats != 0) + 8 * home + 1) / 2 * 16;
    const unsigned locals = (data >> 23) * 16 - saved;
    // save_lrpair has no writeback form. When x19 and lr are the first
    // pair, a separate sub sp precedes their store (and add follows their load).
    const unsigned integer_ops = (ints + (cr == 1) + 1) / 2 + (ints == 1 && cr == 1);
    const unsigned saves = integer_ops + (floats ? (floats + 2) / 2 : 0) + 4 * home;
    const unsigned prologue = saves + (locals != 0) + (locals > 4080) + (cr >= 2) + (cr >= 2 && locals > 512) + (cr == 2);
    return (struct kova_arm_packed){cr, ints, saved, locals, integer_ops, saves, prologue};
}

// Unlike x64, the only registers an unwind instruction can use as a base are sp and fp.
// No other saved register is needed except lr. At a fault the current instruction has not run.
static bool kova_walk_unwind(struct kova_sys_walk *w, uintptr_t image, const RUNTIME_FUNCTION *row) {
    const uintptr_t in = (w->pc - image - row->BeginAddress) / 4;
    const uint32_t data = row->UnwindData;
    uint64_t sp = w->sp, fp = w->fp, lr = w->lr;
    bool ok = true;
    if (data & 3) {
        const struct kova_arm_packed p = kova_arm_packed(data);
        if ((data & 3) == 3 || p.locals > 8192) return false;
        const unsigned length = data >> 2 & 2047;
        if (in >= length) return false;
        uintptr_t done = (data & 3) == 2 ? UINTPTR_MAX : in;
        // Packed epilogues reverse the prologue except for setting fp and
        // homing arguments. Count only the instructions still to undo.
        const unsigned homes = (data >> 20 & 1) * 4;
        const unsigned left = length - in - 1;
        if ((data & 3) == 1 && left + homes + (p.cr >= 2) <= p.prologue) {
            done = left + (left > p.saves - homes ? homes : 0);
        }
        const unsigned sign = p.cr == 2; // pacibsp precedes all saves
        if (done > sign + p.saves) {
            if (p.cr >= 2 && done >= p.prologue - 1) {
                if (done >= p.prologue) sp = fp;
                fp = kova_walk_read(w, sp, &ok);
                lr = kova_walk_read(w, sp + 8, &ok);
            }
            sp += p.locals > 4080 && done == sign + p.saves + 1 ? 4080 : p.locals;
        }
        if (p.cr == 1 && done >= p.integer_ops) lr = kova_walk_read(w, sp + 8 * p.ints, &ok);
        if (done > sign) sp += p.saved;
        if (sign && done) lr = kova_arm_pc(lr);
    } else {
        // Reverse order. end_c ends the actual prologue, but the codes after it
        // still apply in full: they describe its parent fragment.
        const uint8_t *end, *code = kova_arm_codes((const uint32_t *)(image + data), in, &end);
        if (!code) return false;
        while (code < end && *code != 0xe4 && ok) {
            const unsigned op = *code++;
            if (op < 0x20) sp += op * 16;
            else if (op < 0x40) sp += (op & 31) * 8;
            else if (op < 0xc0) {
                const unsigned offset = (op & 63) * 8;
                const uint64_t pair = op < 0x80 ? sp + offset : sp;
                fp = kova_walk_read(w, pair, &ok);
                lr = kova_walk_read(w, pair + 8, &ok);
                if (op >= 0x80) sp += offset + 8;
            } else if (op < 0xdf) {
                if (code == end) return false;
                const unsigned arg = *code++, bits = op << 8 | arg;
                if (op < 0xc8) sp += (bits & 2047) * 16; // alloc_m
                else if (op < 0xd0) { // save_regp, save_regp_x
                    if (op >= 0xcc) sp += ((arg & 63) + 1) * 8;
                } else if (op < 0xd4) { // save_reg
                    if ((bits >> 6 & 15) == 10) fp = kova_walk_read(w, sp + (arg & 63) * 8, &ok);
                    if ((bits >> 6 & 15) == 11) lr = kova_walk_read(w, sp + (arg & 63) * 8, &ok);
                } else if (op < 0xd6) { // save_reg_x
                    if ((bits >> 5 & 15) == 10) fp = kova_walk_read(w, sp, &ok);
                    if ((bits >> 5 & 15) == 11) lr = kova_walk_read(w, sp, &ok);
                    sp += ((arg & 31) + 1) * 8;
                } else if (op < 0xd8) lr = kova_walk_read(w, sp + (arg & 63) * 8 + 8, &ok); // save_lrpair
                else if (op == 0xda || op == 0xdb) sp += ((arg & 63) + 1) * 8;
                else if (op == 0xde) sp += ((arg & 31) + 1) * 8;
            } else if (op == 0xe0 && end - code >= 3) {
                sp += (code[0] << 16 | code[1] << 8 | code[2]) * 16;
                code += 3;
            } else if (op == 0xe1) sp = fp;
            else if (op == 0xe2 && code < end) sp = fp - 8 * *code++;
            else if (op == 0xfc) lr = kova_arm_pc(lr);
            else if (op != 0xe3 && op != 0xe5 && op != 0xe6) return false;
        }
        if (code == end) return false;
    }
    if (!ok || !lr || sp < w->sp || sp > w->hi || (sp == w->sp && !w->leaf)) return false;
    w->pc = lr, w->sp = sp, w->fp = fp, w->lr = 0, w->leaf = false;
    return true;
}

static bool kova_walk_leave(struct kova_sys_walk *w) {
    ULONG_PTR image;
    const RUNTIME_FUNCTION *row = RtlLookupFunctionEntry(w->pc, &image, NULL);
    if (row != NULL) return kova_walk_unwind(w, image, row);
    if (!w->leaf || !w->lr) return false;
    w->pc = w->lr, w->lr = 0, w->leaf = false;
    return true;
}

static void kova_walk_from(struct kova_sys_walk *w, const CONTEXT *at) {
    ULONG_PTR lo, hi;
    GetCurrentThreadStackLimits(&lo, &hi);
    *w = (struct kova_sys_walk){.pc = at->Pc, .sp = at->Sp, .fp = at->Fp, .lr = at->Lr, .hi = hi};
    if (at->Sp < kova_stack_pointer()) w->hi = 0;
}
#endif

__attribute__((noinline)) KOVA_SYS void kova_sys_walk_start(struct kova_sys_walk *w, const struct kova_sys_fault *fault) {
    if (fault != NULL) {
        kova_walk_from(w, fault->os);
        w->leaf = true;
        if (!kova_walk_leave(w)) w->pc = 0;
        return;
    }
    CONTEXT at;
    RtlCaptureContext(&at);
    kova_walk_from(w, &at);
    // This function's frame and its caller's end as each returns: out of both while they are there to read.
    if (!kova_walk_leave(w) || !kova_walk_leave(w)) w->pc = 0;
}

KOVA_SYS uintptr_t kova_sys_walk_next(struct kova_sys_walk *w, uintptr_t *frame) {
    if (w->pc == 0) return 0;
    const uintptr_t at = w->pc;
    *frame = w->fp; // Kova's own code keeps its frame there
    if (!kova_walk_leave(w)) w->pc = 0;
    return at;
}

#endif
