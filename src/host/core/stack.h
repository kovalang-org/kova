// The stack a deep check runs on: whether the running one is low, and a check carried on at a fresh one.
#include <errno.h>
#include <stdint.h>

#define FRESH_STACK_SIZE ((size_t)64 << 20)

static _Thread_local struct stack_bounds native_stack;

bool kovac_host_stack_low(void) {
    uintptr_t at = (uintptr_t)__builtin_frame_address(0);
    int low = kovac_host_hooks()->fiber_low(at);
    if (low >= 0) return low;
    if (!native_stack.top && !stack_bounds()) return true;
    uintptr_t left = at - native_stack.bottom;
    size_t size = native_stack.top - native_stack.bottom;
    size_t reserve = size / 2;
    if (reserve > (8u << 20)) reserve = 8u << 20;
    return left >= size || left < reserve;
}

struct stack_call {
    kovac_host_resume resume;
    void *state;
    const void *options;
    void *result;
    size_t guard;
    int error;
};

static void *run_on_stack(void *arg) {
    struct stack_call *call = arg;
    if (!stack_bounds() || !kovac_host_hooks()->register_worker(native_stack.top,
            native_stack.top - native_stack.bottom + call->guard)) {
        call->error = ENOMEM;
    } else {
        call->resume(call->state, call->options, call->result);
    }
    return call;
}

struct written_borrows {
    kovac_written_resume resume;
    void *reader, *names, *store, *diags;
};

static void resume_written(void *state, const void *source, void *call) {
    struct written_borrows *b = state;
    b->resume(b->reader, source, b->names, b->store, b->diags, call);
}

int32_t kovac_host_fresh_written(kovac_written_resume resume, void *reader, const void *source,
                                 void *names, void *store, void *diags, void *call) {
    struct written_borrows b = {resume, reader, names, store, diags};
    return kovac_host_fresh_stack(resume_written, &b, source, call);
}

struct walk_borrows {
    kovac_walk_resume resume;
    void *state, *input;
    const void *arena;
};

static void resume_walk(void *state, const void *source, void *call) {
    struct walk_borrows *b = state;
    b->resume(b->state, source, b->arena, b->input, call);
}

int32_t kovac_host_fresh_walk(kovac_walk_resume resume, void *state, const void *source,
                              const void *arena, void *input, void *call) {
    struct walk_borrows b = {resume, state, input, arena};
    return kovac_host_fresh_stack(resume_walk, &b, source, call);
}
