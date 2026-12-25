// `std::process` operations: `std::os`'s
// `process_start`, `process_output`, `child_*`, `process_pipe` and `process_find`. A simulated world's
// children are `sim_process.h`'s: each function here takes the world, or a child's, and gives a
// simulated one's there.

// A child to start: what `os::process_start` was given.
struct kova_launch {
    kova_string program, cwd;
    const kova_string *args, *steps, *values;
    size_t arg_count, step_count;
    const uint8_t *bytes;
    size_t byte_count;
    uint8_t stdin_kind;
    int stdin_fd, stdout_fd, stderr_fd;
    bool own_group;
    const char *at;
    // What the start gives: the child's record, the system's own, or NULL, and the failure.
    void *child;
    uint8_t failure;
};

// What a system answers for its real processes (`os/sys.h`, "Subjects an OS may lack"): 0, or the failure,
// or the reason `stop` stopped with. No processes: 4, another failure, from the executable, the start and
// the pipe, and `KOVA_UNKNOWN_PROGRAM` from the find, so nothing asks the others, but the pid, which is 0.
KOVA_SYS uint32_t kova_real_process_pid(void);
// The path of this program's own file, a new string, in place of `*out`.
KOVA_SYS uint8_t kova_real_process_executable(kova_string *out, const char *at);
// Starts `job`, valid (`kova_process_valid`), and fills in what it gives.
KOVA_SYS void kova_real_process_start(struct kova_launch *job);
KOVA_SYS uint8_t kova_real_process_output(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at);
KOVA_SYS uint8_t kova_real_child_wait(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, const char *at);
KOVA_SYS uint8_t kova_real_child_signal(void *child, uint8_t number);
KOVA_SYS uint32_t kova_real_child_pid(const void *child);
KOVA_SYS void kova_real_child_detach(void *child, const char *at);
KOVA_SYS void kova_real_child_drop(void *child, const char *at);
KOVA_SYS uint8_t kova_real_process_pipe(int32_t *reader, int32_t *writer);
// Where the environment the steps make (`kova_process_valid`) finds the program `name`, in place of `*out`.
KOVA_SYS uint8_t kova_real_process_find(kova_string name, const kova_string *steps, const kova_string *values, size_t step_count, kova_string *out, const char *at);

// This program's own file in every simulated world, `testing::SIMULATED_EXECUTABLE`.
#define KOVA_SIM_EXECUTABLE "/work/program"

// `os::process_pid(world)`: a simulated world's, `KOVA_SIM_PID`, or a child's.
KOVA_RT uint32_t kova_os_process_pid(void *world, const char *at) {
    if (world == NULL) return kova_real_process_pid();
    return kova_sim_proc_now(kova_sim_here(world, at))->pid;
}

// `os::process_executable(world, mut out)`: its path on the real OS.
KOVA_RT uint8_t kova_os_process_executable(void *world, kova_string *out, const char *at) {
    if (world == NULL) return kova_real_process_executable(out, at);
    kova_sim_here(world, at);
    kova_drop_string(out);
    *out = kova_clone_string(KOVA_STRING(KOVA_SIM_EXECUTABLE, sizeof KOVA_SIM_EXECUTABLE - 1), at);
    return 0;
}

// Whether `s` holds a NUL, which C would read as its end.
static bool kova_has_nul(kova_string s) {
    return s.len > 0 && memchr(s.ptr, 0, s.len) != NULL;
}

// 0 where the program, its arguments, its working directory where it has one, and each
// change to its environment can reach C as they are, else 4, another failure: a NUL, or a
// name that is empty or holds `=`.
static uint8_t kova_process_valid(kova_string program, const kova_string *args, size_t arg_count, const kova_string *steps, const kova_string *values, size_t step_count, kova_string cwd) {
    if (kova_has_nul(program) || (cwd.ptr != NULL && kova_has_nul(cwd))) return 4;
    for (size_t i = 0; i < arg_count; i++) {
        if (kova_has_nul(args[i])) return 4;
    }
    for (size_t i = 0; i < step_count; i++) {
        if (steps[i].ptr[0] == '*') continue;
        const kova_string name = {steps[i].ptr + 1, steps[i].len - 1, 0};
        if (name.len == 0 || memchr(name.ptr, '=', name.len) != NULL || kova_has_nul(name) || kova_has_nul(values[i])) return 4;
    }
    return 0;
}

// `os::process_start`: the child's record, or NULL with `*failure` set.
// stdout and stderr: a descriptor, -1 for null, -3 for capture, or -2 for
// stderr to follow stdout. The supplied descriptors stay owned by `std`.
KOVA_RT void *kova_native_os_process_start_ref(void *world, const kova_string *name, const struct kova_native_strings *arg_list, const struct kova_native_strings *step_list, const struct kova_native_strings *value_list, bool has_cwd, const kova_string *dir, bool own_group, uint8_t stdin_kind, int32_t stdin_fd, const struct kova_native_bytes *input, int32_t stdout_fd, int32_t stderr_fd, uint8_t *failure, const char *at) {
    const kova_string program = *name, cwd = has_cwd ? *dir : (kova_string){0};
    const kova_string *args = arg_list->items, *steps = step_list->items, *values = value_list->items;
    const size_t arg_count = arg_list->count, step_count = step_list->count;
    const uint8_t *bytes = input->items;
    const size_t byte_count = input->count;
    *failure = kova_process_valid(program, args, arg_count, steps, values, step_count, cwd);
    if (*failure != 0) return NULL;
    if (world != NULL) {
        struct kova_world *w = kova_sim_change(world, at);
        if (w == NULL) {
            *failure = KOVA_CANCELLED;
            return NULL;
        }
        return kova_sim_child_start(w, program, args, arg_count, steps, step_count, values, cwd, stdin_kind, stdin_fd, bytes, byte_count, stdout_fd, stderr_fd, failure, at);
    }
    struct kova_launch job = {.program = program, .cwd = cwd, .args = args, .steps = steps, .values = values,
                              .arg_count = arg_count, .step_count = step_count, .bytes = bytes, .byte_count = byte_count,
                              .stdin_kind = stdin_kind, .stdin_fd = stdin_fd, .stdout_fd = stdout_fd, .stderr_fd = stderr_fd,
                              .own_group = own_group, .at = at};
    kova_real_process_start(&job);
    *failure = job.failure;
    return job.child;
}

// `os::process_output`: how the child ended and what it wrote to its pipes until then, without waiting
// for a descendant that holds one. Stop returns only its error; `run` drops the child.
KOVA_RT uint8_t kova_os_process_output(void *world, void *stop, void *child, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) {
    if (world != NULL) return kova_sim_child_output(child, stop, code, signal_number, out, err, at);
    return kova_real_process_output(child, stop, code, signal_number, out, err, at);
}

// `os::child_wait(stop, child, mut code, mut signal)`: waits for the child's end, and gives how
// it ended, as `process_output`; again after it has, the same. A stop ends the wait with its reason, the child left running; a
// stop cancelled already does nothing, and a time limit passed already asks once, as
// `os::file_lock` tries the lock once. 4 where its end was taken elsewhere.
KOVA_RT uint8_t kova_os_child_wait(void *world, void *stop, void **child, uint32_t *code, uint8_t *signal_number, const char *at) {
    if (world != NULL) return kova_sim_child_wait(*child, stop, code, signal_number, at);
    return kova_real_child_wait(*child, stop, code, signal_number, at);
}

// `os::child_signal(child, number)`: sends the signal numbered `number` to the child, or to its group
// where it leads one. A child whose end this program has taken, or that has none left to take, takes it as nothing. Gives 0, or the
// failure.
KOVA_RT uint8_t kova_os_child_signal(void *world, void *child, uint8_t number, const char *at) {
    if (world != NULL) return kova_sim_child_signal(child, number, at);
    return kova_real_child_signal(child, number);
}

// `os::child_pid(child)`: its process id.
KOVA_RT uint32_t kova_os_child_pid(void *world, void *child, const char *at) {
    (void)at;
    if (world != NULL) return ((const struct kova_sim_child *)child)->proc.pid;
    return kova_real_child_pid(child);
}

// `os::child_detach(child)`: the child lives on, whatever its drop.
KOVA_RT void kova_os_child_detach(void *world, void *child, const char *at) {
    if (world != NULL) {
        kova_sim_here(world, at);
        ((struct kova_sim_child *)child)->detached = true;
        return;
    }
    kova_real_child_detach(child, at);
}

// `os::child_drop(child)`: a child still running is ended, its group where it leads
// one, without waiting for its end. Its record freed.
KOVA_RT void kova_os_child_drop(void *world, void *child, const char *at) {
    if (world != NULL) {
        kova_sim_child_drop(child, at);
        return;
    }
    kova_real_child_drop(child, at);
}

// `os::process_pipe(world, mut reader, mut writer)`: a pipe, its two ends into `*reader` and
// `*writer`, each closed in a child's `exec` but where it is given as a standard stream, and
// 0, or the failure; a simulated world's, `kova_sim_pipe_new`'s.
KOVA_RT uint8_t kova_os_process_pipe(void *world, int32_t *reader, int32_t *writer, const char *at) {
    if (world != NULL) {
        kova_sim_pipe_new(kova_sim_here(world, at), reader, writer, at);
        *reader += 3;
        *writer += 3;
        return 0;
    }
    return kova_real_process_pipe(reader, writer);
}

// `os::process_find(world, name, steps, values, mut out)`.
KOVA_RT uint8_t kova_native_os_process_find_ref(void *world, const kova_string *named, const struct kova_native_strings *step_list, const struct kova_native_strings *value_list, kova_string *out, const char *at) {
    const kova_string name = *named;
    const kova_string *steps = step_list->items, *values = value_list->items;
    const size_t step_count = step_list->count;
    const uint8_t invalid = kova_process_valid(name, NULL, 0, steps, values, step_count, (kova_string){0});
    if (invalid != 0) return invalid;
    if (world != NULL) {
        // The process's own environment, as `std` gives no changes here.
        struct kova_world *w = kova_sim_here(world, at);
        size_t node;
        kova_string found = {0};
        const uint8_t failure = kova_sim_program_find(w, name, kova_sim_proc_now(w), &node, &found, at);
        if (failure != 0) return kova_sim_nothing(failure) || failure == 6 ? KOVA_UNKNOWN_PROGRAM : failure;
        kova_drop_string(out);
        *out = found;
        return 0;
    }
    return kova_real_process_find(name, steps, values, step_count, out, at);
}
