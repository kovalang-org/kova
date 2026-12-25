// A simulated world's pipes, terminal and children. A child created from a program
// registered with `testing::set_program` runs as a task of the world in its seeded turns.
// The runner calls the registered function with the child's streams, environment, working
// directory and `io`. That `io` belongs to the same world but uses the child's own stop.

// The signals the world itself ends a child by, numbered as every system numbers them
// (`os::signal_number`).
#define KOVA_SIM_KILL 9
#define KOVA_SIM_BROKEN_PIPE 13

// A write to a pipe that nobody can read any more (`kova_sim_desc_put`): `std::IoError.Other`,
// apart from the others only until `kova_os_sim_write` has looked whose it was.
#define KOVA_SIM_UNREAD 255

// Takes `t` into the list `*list` of `*count` tasks that wait.
static void kova_sim_keep(struct kova_turn ***list, size_t *count, struct kova_turn *t, const char *at) {
    *list = kova_resize(*list, *count + 1, sizeof **list, at);
    (*list)[(*count)++] = t;
}

// Wait in the list for a change or for `stop` to stop; `why` and `fix` phrase a deadlock.
// Give back the turn to remove from the list if still there. Without turns, only a time
// limit can end the wait: the clock moves there at once.
static struct kova_turn *kova_sim_wait_on(struct kova_world *w, struct kova_turn ***list, size_t *count, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    if (w->turns == NULL) {
        kova_sim_wait_alone(w, stop, why, fix, at);
        return NULL;
    }
    struct kova_turn *me = kova_sim_me(w);
    kova_sim_keep(list, count, me, at);
    kova_sim_wait(w, stop, why, fix, at);
    return me;
}

// Wait on a list whose address stays fixed across a turn (a child's).
static void kova_sim_wait_in(struct kova_world *w, struct kova_turn ***list, size_t *count, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    struct kova_turn *me = kova_sim_wait_on(w, list, count, stop, why, fix, at);
    if (me != NULL) kova_sim_forget(*list, count, me);
}

// One more reference to description `d`, where it is one of `opens`.
static void kova_sim_desc_hold(struct kova_world *w, int32_t d) {
    if (d >= 0) w->opens[d].refs++;
}

// A reference to description `d` is let go of: at the last, a file's node is released, and a
// pipe's other end told.
static void kova_sim_desc_drop(struct kova_world *w, int32_t d) {
    if (d < 0) return;
    struct kova_sim_open *o = &w->opens[d];
    if (o->refs == 0 || --o->refs > 0) return;
    kova_drop_string(&o->name);
    o->name = KOVA_STRING("", 0);
    if (o->kind == KOVA_SIM_FILE) {
        w->nodes[o->node].opens--;
        kova_sim_release(w, o->node);
    } else if (o->kind == KOVA_SIM_PIPE_READ || o->kind == KOVA_SIM_PIPE_WRITE) {
        struct kova_sim_pipe *pp = &w->pipes[o->pipe];
        kova_sim_wake_all(pp->waiting, &pp->waiting_count);
        if (o->kind == KOVA_SIM_PIPE_READ) {
            kova_bytes_free(pp->data);
            pp->data = (struct kova_bytes){0};
            pp->pos = 0;
            free(pp->waiting);
            pp->waiting = NULL;
        }
    }
}

// Whether description `d` is the terminal: the world's standard streams, or `/dev/tty`,
// under `testing::set_terminal`.
static bool kova_sim_is_terminal(const struct kova_world *w, int32_t d) {
    if (!w->terminal) return false;
    if (d >= 0) return w->opens[d].kind == KOVA_SIM_TERMINAL;
    return d != KOVA_SIM_NULL;
}

// Writes the bytes to description `d`. The world's standard output and error are kept for
// `testing::stdout` and `testing::stderr`; at the terminal, what any of its streams writes is
// shown, `testing::stdout`. A pipe keeps them for its reader, or gives `KOVA_SIM_UNREAD` once the
// last reference to the read end has gone; a file's failure is `std::IoError`'s. Writing never waits.
static uint8_t kova_sim_desc_put(struct kova_world *w, int32_t d, const uint8_t *items, size_t count) {
    if (count == 0 || d == KOVA_SIM_NULL) return 0;
    if (kova_sim_is_terminal(w, d)) {
        kova_put(&w->out, items, count);
        return 0;
    }
    if (d < 0) {
        if (d != KOVA_SIM_IN) kova_put(d == KOVA_SIM_OUT ? &w->out : &w->err, items, count);
        return 0;
    }
    struct kova_sim_open *o = &w->opens[d];
    if (o->kind == KOVA_SIM_PIPE_READ) return 0;
    if (o->kind == KOVA_SIM_PIPE_WRITE) {
        struct kova_sim_pipe *pp = &w->pipes[o->pipe];
        if (w->opens[pp->reader].refs == 0) return KOVA_SIM_UNREAD;
        kova_put(&pp->data, items, count);
        kova_sim_wake_all(pp->waiting, &pp->waiting_count);
        return 0;
    }
    return kova_sim_file_write(w, o, items, count);
}

// The next bytes of the world's standard input, what is typed at its terminal, at most
// `count`, put at `items`: how many, 0 at its end. At the terminal in its line mode, a line
// at a time, `\n` included, echoed as it is read; inside a `tty::Raw`, a byte at a time, as
// keys pressed one by one (provisional).
static int64_t kova_sim_typed(struct kova_world *w, bool terminal, uint8_t *items, size_t count) {
    size_t n = w->in.f_count - w->in_pos;
    if (n > count) n = count;
    // Empty input can have a null pointer. Return before computing an offset or passing
    // the pointer to `memchr` or `memcpy`, which require valid pointers even for zero bytes.
    if (n == 0) return 0;
    const uint8_t *in = (const uint8_t *)w->in.f_items + w->in_pos;
    const bool lines = terminal && w->raw == 0;
    if (terminal && !lines && n > 1) n = 1;
    if (lines) {
        const uint8_t *nl = memchr(in, '\n', n);
        if (nl != NULL) n = (size_t)(nl - in) + 1;
    }
    memcpy(items, in, n);
    w->in_pos += n;
    if (lines) kova_put(&w->out, items, n);
    return (int64_t)n;
}

// Reads the next bytes of description `d`, at most `count`, put at `items`: how many, at
// least one, 0 at its end, or the reason `stop` stopped with, negative. A pipe with nothing
// in it waits, through `stop`, until a write or the close of its write end everywhere. The
// null device, and a write end, are at their end.
static int64_t kova_sim_desc_get(struct kova_world *w, const void *stop, int32_t d, uint8_t *items, size_t count, const char *at) {
    if (kova_sim_is_terminal(w, d) || d == KOVA_SIM_IN) return kova_sim_typed(w, kova_sim_is_terminal(w, d), items, count);
    if (d < 0) return 0;
    struct kova_sim_open *o = &w->opens[d];
    if (o->kind == KOVA_SIM_PIPE_WRITE) return 0;
    if (o->kind == KOVA_SIM_FILE) {
        const size_t n = kova_sim_file_get(&w->nodes[o->node].file, o->pos, items, count);
        o->pos += n;
        return (int64_t)n;
    }
    const size_t pipe = o->pipe;
    struct kova_sim_pipe *pp = &w->pipes[pipe];
    for (;;) {
        const size_t left = pp->data.f_count - pp->pos;
        if (left > 0) {
            const size_t n = left < count ? left : count;
            memcpy(items, (const uint8_t *)pp->data.f_items + pp->pos, n);
            pp->pos += n;
            if (pp->pos == pp->data.f_count) pp->pos = pp->data.f_count = 0;
            return (int64_t)n;
        }
        if (w->opens[pp->writer].refs == 0 || w->opens[pp->reader].refs == 0) return 0;
        const int r = kova_stop_reason(stop);
        if (r != 0) return -(int64_t)r;
        struct kova_turn *me = kova_sim_wait_on(w, &pp->waiting, &pp->waiting_count, stop, "reads a pipe whose write end is open where nothing writes to it", "give the write end to what writes, as a child's `process::Stdout.File{ file: pipe.writer }`, so it is closed here and the read ends when that does, or read through an `io` that stops, as `io.within(5s)`", at);
        // Another task may have opened a pipe, moving the array while this task waited.
        pp = &w->pipes[pipe];
        if (me != NULL) kova_sim_forget(pp->waiting, &pp->waiting_count, me);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return -(int64_t)stopped;
    }
}

// A new pipe of the world: the places in `opens` of its read end and its write end, each
// with one reference, into `*reader` and `*writer`.
static void kova_sim_pipe_new(struct kova_world *w, int32_t *reader, int32_t *writer, const char *at) {
    w->pipes = kova_resize(w->pipes, w->pipe_count + 1, sizeof *w->pipes, at);
    const size_t k = w->pipe_count++;
    char name[48];
    snprintf(name, sizeof name, "pipe:[%zu]", k + 1);
    const kova_string named = KOVA_STRING(name, strlen(name));
    const size_t r = kova_sim_open_new(w, KOVA_SIM_PIPE_READ, 0, false, kova_clone_string(named, at), at);
    const size_t wr = kova_sim_open_new(w, KOVA_SIM_PIPE_WRITE, 0, false, kova_clone_string(named, at), at);
    w->opens[r].pipe = k;
    w->opens[wr].pipe = k;
    w->pipes[k] = (struct kova_sim_pipe){.reader = r, .writer = wr};
    *reader = (int32_t)r;
    *writer = (int32_t)wr;
}

// `os::sim_set_terminal(world, columns, rows)`: its standard streams and `/dev/tty` are one
// terminal of that size from now on.
KOVA_RT void kova_os_sim_set_terminal(void *world, uint16_t columns, uint16_t rows, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    w->terminal = true;
    w->columns = columns;
    w->rows = rows;
}

// `os::tty_open` on a simulated world: a new description of its terminal, `/dev/tty`, its
// file number into `*out`, and 0; 5 where it has none.
static uint8_t kova_sim_tty_open(struct kova_world *w, int32_t *out, const char *at) {
    if (!w->terminal) return 5;
    *out = (int32_t)(3 + kova_sim_open_new(w, KOVA_SIM_TERMINAL, 0, false, kova_clone_string(KOVA_STRING("/dev/tty", 8), at), at));
    return 0;
}

// `os::tty_read_line` on a simulated world: the next line typed, without its `\n`, echoed
// unless `secret`, `\n` too; 200 at the end of what was typed, 201 for a line longer than
// `longest`, read whole.
static uint8_t kova_sim_tty_line(struct kova_world *w, const void *stop, bool secret, size_t longest, kova_string *line, const char *at) {
    const int r = kova_stop_reason(stop);
    if (r != 0) return (uint8_t)r;
    if (w->in_pos >= w->in.f_count) return 200;
    const uint8_t *in = (const uint8_t *)w->in.f_items + w->in_pos;
    const size_t left = w->in.f_count - w->in_pos;
    const uint8_t *nl = memchr(in, '\n', left);
    const size_t n = nl == NULL ? left : (size_t)(nl - in);
    w->in_pos += nl == NULL ? n : n + 1;
    if (!secret) kova_put(&w->out, in, nl == NULL ? n : n + 1);
    if (n > longest) return 201;
    kova_drop_string(line);
    *line = kova_clone_string((kova_string){in, n, 0}, at);
    return 0;
}

// A child of the world: its process, the record its task runs as, and what a
// `process::Child`, or `run`, reads of it.
struct kova_sim_child {
    // Its program's task, in the world's turns, as `kova_task_now` names it while it runs.
    struct kova_task task;
    struct kova_sim_proc proc;
    // What `testing::set_program` put on its file, and its arguments, the program as given
    // first.
    struct kova_sim_program *program;
    kova_string *args;
    size_t arg_count;
    // The stop of its `io`, which its end by a signal stops.
    struct kova_stop stop;
    // How it ended, once `proc.ended`: its exit code, or the number of the signal, else 0.
    uint32_t code;
    uint8_t signal;
    // Its task has ended; a `process::Child`, or `run`, holds it; its handle was detached.
    bool done;
    bool held;
    bool detached;
    // The tasks that wait for its end.
    struct kova_turn **waiting;
    size_t waiting_count;
    // `run`'s: the read ends of the pipes its standard output and error go to, -1 for none.
    int32_t kept[2];
};

// Child `c` has ended, as its program returned `code`, or the signal numbered `signal` ended
// it: its `io` stops, its standard streams and its `fs::Lock`s are let go of, so a pipe it
// wrote to ends and a lock it held is free once a wait for it returns, and what its task,
// as it runs on, would change fails (`kova_sim_change`); the tasks that wait for it check
// again.
static void kova_sim_child_ends(struct kova_sim_child *c, uint32_t code, uint8_t signal) {
    struct kova_world *w = c->proc.world;
    c->proc.ended = true;
    c->code = code;
    c->signal = signal;
    kova_stop_cancel(&c->stop, KOVA_CANCELLED, w);
    for (int k = 0; k < 3; k++) {
        kova_sim_desc_drop(w, c->proc.std[k]);
        c->proc.std[k] = KOVA_SIM_NULL;
    }
    kova_fslock_proc_ends(w, &c->proc);
    kova_sim_wake_all(c->waiting, &c->waiting_count);
}

// `os::sim_write(world, fd, bytes)`: as `os::write`, on the current process's file number.
// Like a Kova executable, a child ends on broken stdout, not on other broken pipes.
KOVA_RT uint8_t kova_os_sim_write(void *world, int32_t fd, const uint8_t *items, size_t count, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_proc *p = kova_sim_proc_now(w);
    const uint8_t failure = kova_sim_desc_put(w, kova_sim_desc(p, fd), items, count);
    if (failure != KOVA_SIM_UNREAD) return failure;
    if (fd == 1 && p->child != NULL) kova_sim_child_ends(p->child, 0, KOVA_SIM_BROKEN_PIPE);
    return 4;
}

// Frees child `c`, whose task has ended and which nothing holds, and takes it out of its
// world's list.
static void kova_sim_child_free(struct kova_sim_child *c) {
    struct kova_world *w = c->proc.world;
    for (size_t i = 0; i < w->child_count; i++) {
        if (w->children[i] != c) continue;
        w->children[i] = w->children[--w->child_count];
        break;
    }
    for (size_t i = 0; i < c->arg_count; i++) kova_drop_string(&c->args[i]);
    free(c->args);
    free(c->waiting);
    kova_sim_proc_free(&c->proc);
    free(c);
}

// The failure of `process_start` and `process_find` where no entry of the `PATH` has the
// program: `std::IoError.UnknownProgram`.
#define KOVA_UNKNOWN_PROGRAM 17

// A child's thread: it waits for its turn, runs the program through the world's `runner`,
// and ends, as `kova_sim_end` ends a task, holding the turns no more.
static void kova_sim_child_main(void *job) {
    struct kova_sim_child *c = job;
    struct kova_world *w = c->proc.world;
    struct kova_turns *s = w->turns;
    struct kova_turn *me = c->task.turn;
    kova_sim_now = w;
    kova_sim_await(me);
    kova_task_now = &c->task;
    const struct kova_sim_child_io io = {{w, &c->stop}};
    const uint8_t code = w->runner(c->program->cell, &io, (void *)c);
    kova_sim_program_drop(c->program);
    kova_task_now = NULL;
    if (!c->proc.ended) kova_sim_child_ends(c, code, 0);
#ifdef KOVA_CHECKED_HEAP
    kova_heap_finish_begin();
#endif
    c->done = true;
    kova_sim_wake_all(c->waiting, &c->waiting_count);
    if (!c->held) kova_sim_child_free(c);
    s->groups--;
    kova_sim_finish_turn(w, s, me);
    kova_sim_now = NULL;
#ifdef KOVA_CHECKED_HEAP
    kova_heap_finish_end();
#endif
}

// `path` walked from the directory `dir`, whose path is `dir_path`, as `kova_sim_resolve`
// walks one from a process's working directory, every link followed.
static uint8_t kova_sim_resolve_in(struct kova_world *w, size_t dir, kova_string dir_path, kova_string path, struct kova_sim_path *p, size_t *node, const char *at) {
    *p = (struct kova_sim_path){.dir = dir};
    if (dir != 0) kova_put(&p->real, dir_path.ptr, dir_path.len);
    size_t k;
    const uint8_t failure = kova_sim_walk_on(w, path, false, p, at);
    return failure != 0 ? failure : kova_sim_lookup(w, p, KOVA_SIM_FOLLOW, node, &k, at);
}

// Whether node `n` is a file its owner may run, as a `PATH` lookup asks.
static bool kova_sim_runnable(const struct kova_world *w, size_t n) {
    return w->nodes[n].kind == 1 && kova_sim_may(w, n, 0100);
}

// The program a child of the variables `vars` and working directory `dir` (its path
// `dir_path`) would run for `name`, as the real OS's lookup finds one (`process.h`): a path
// where it holds a `/`, else the first absolute entry of its `PATH` with a file its owner
// may run. Its node into `*node`, the path it was found at into `*found`, and 0; 17 where no
// entry has it, or there is no `PATH`; for a path, the walk's failure or 6 where what is
// there can't be run.
static uint8_t kova_sim_program_find(struct kova_world *w, kova_string name, const struct kova_sim_proc *view, size_t *node, kova_string *found, const char *at) {
    struct kova_sim_path p;
    if (name.len > 0 && memchr(name.ptr, '/', name.len) != NULL) {
        const uint8_t failure = kova_sim_resolve_in(w, view->cwd, view->cwd_path, name, &p, node, at);
        kova_bytes_free(p.real);
        if (failure != 0) return failure;
        if (!kova_sim_runnable(w, *node)) return 6;
        *found = kova_clone_string(name, at);
        return 0;
    }
    const struct kova_sim_var *path = NULL;
    for (size_t i = 0; i < view->var_count; i++) {
        if (kova_eq_string(view->vars[i].name, KOVA_STRING("PATH", 4))) path = &view->vars[i];
    }
    if (path == NULL) return KOVA_UNKNOWN_PROGRAM;
    const kova_string all = path->value;
    for (size_t i = 0; i <= all.len;) {
        size_t end = i;
        while (end < all.len && all.ptr[end] != ':') end++;
        if (end > i && all.ptr[i] == '/') {
            struct kova_bytes full = {0};
            kova_put(&full, all.ptr + i, end - i);
            kova_putc(&full, '/');
            kova_put(&full, name.ptr, name.len);
            const kova_string spelled = {full.f_items, full.f_count, 0};
            const uint8_t failure = kova_sim_resolve_in(w, 0, KOVA_STRING("", 0), spelled, &p, node, at);
            kova_bytes_free(p.real);
            if (failure == 0 && kova_sim_runnable(w, *node)) {
                *found = kova_bytes_string(full);
                return 0;
            }
            kova_bytes_free(full);
        }
        i = end + 1;
    }
    return KOVA_UNKNOWN_PROGRAM;
}

// The variables of `from`, the changes applied in order, as `kova_env_of` applies them to
// this program's (`os/posix/process.h`), into `to`: `+` puts a variable last, `-` removes it, `*`
// clears every one.
static void kova_sim_env_of(const struct kova_sim_proc *from, struct kova_sim_proc *to, const kova_string *steps, const kova_string *values, size_t step_count, const char *at) {
    for (size_t i = 0; i < from->var_count; i++) kova_sim_set_var(to, from->vars[i].name, from->vars[i].value, at);
    for (size_t i = 0; i < step_count; i++) {
        if (steps[i].ptr[0] == '*') {
            kova_sim_vars_free(to);
            continue;
        }
        const kova_string name = {steps[i].ptr + 1, steps[i].len - 1, 0};
        struct kova_sim_var *v = kova_sim_find_var(to, name);
        if (v != NULL) {
            kova_drop_string(&v->name);
            kova_drop_string(&v->value);
            memmove(v, v + 1, (size_t)(to->vars + to->var_count - (v + 1)) * sizeof *v);
            to->var_count--;
        }
        if (steps[i].ptr[0] == '+') kova_sim_set_var(to, name, values[i], at);
    }
}

// `os::process_start` on a simulated world: the child of the program at the file `program`
// names, as the real OS's (`process.h`), its standard streams the descriptions the file
// numbers given refer to in the process whose task runs, which it holds; `Bytes` a file of
// the disk with no name; `run`'s pipes (-3) new. It starts as a task of the world, which
// runs in its turn, and has the next pid. NULL with the failure in `*failure`: 17 or 5 where
// no program is found, as on the real OS, 6 for a file it may not run, 4 for one that holds
// no program, as one the OS can't run (`ENOEXEC`), and a working directory's own.
static void *kova_sim_child_start(struct kova_world *w, kova_string program, const kova_string *args, size_t arg_count, const kova_string *steps, size_t step_count, const kova_string *values, kova_string cwd, uint8_t stdin_kind, int32_t stdin_fd, const uint8_t *bytes, size_t byte_count, int32_t stdout_fd, int32_t stderr_fd, uint8_t *failure, const char *at) {
    struct kova_sim_proc *parent = kova_sim_proc_now(w);
    struct kova_sim_child *c = kova_alloc(sizeof *c, at);
    *c = (struct kova_sim_child){.kept = {-1, -1}};
    struct kova_sim_proc *p = &c->proc;
    *p = (struct kova_sim_proc){.world = w, .child = c, .std = {KOVA_SIM_NULL, KOVA_SIM_NULL, KOVA_SIM_NULL}, .cwd = parent->cwd};
    p->cwd_path = kova_clone_string(parent->cwd_path, at);
    kova_sim_env_of(parent, p, steps, values, step_count, at);
    *failure = 0;
    if (cwd.ptr != NULL) {
        struct kova_sim_path walked;
        size_t node;
        uint8_t f = kova_sim_resolve_in(w, parent->cwd, parent->cwd_path, cwd, &walked, &node, at);
        if (f == 0 && w->nodes[node].kind != 2) f = 9;
        if (f == 0 && !kova_sim_may(w, node, 0100)) f = 6;
        if (f == 0) {
            p->cwd = node;
            kova_drop_string(&p->cwd_path);
            p->cwd_path = kova_sim_real(&walked);
        } else {
            kova_bytes_free(walked.real);
            *failure = f == 9 ? 9 : kova_sim_nothing(f) ? 5 : f;
        }
    }
    size_t node = 0;
    kova_string found = {0};
    if (*failure == 0) *failure = kova_sim_program_find(w, program, p, &node, &found, at);
    kova_drop_string(&found);
    if (*failure == 0 && w->nodes[node].program == NULL) *failure = 4;
    if (*failure != 0) {
        kova_sim_proc_free(p);
        free(c);
        return NULL;
    }
    c->program = w->nodes[node].program;
    c->program->refs++;
    c->args = kova_alloc((arg_count + 1) * sizeof *c->args, at);
    c->args[0] = kova_clone_string(program, at);
    for (size_t i = 0; i < arg_count; i++) c->args[i + 1] = kova_clone_string(args[i], at);
    c->arg_count = arg_count + 1;
    if (stdin_kind == 1) {
        const size_t file = kova_sim_node_new(w, 1, 0400, 0, at);
        kova_sim_file_put(&w->nodes[file].file, 0, bytes, byte_count, at);
        p->std[0] = (int32_t)kova_sim_open_new(w, KOVA_SIM_FILE, file, false, KOVA_STRING("", 0), at);
    } else if (stdin_kind == 2) {
        p->std[0] = kova_sim_desc(parent, stdin_fd);
        kova_sim_desc_hold(w, p->std[0]);
    }
    const int32_t given[2] = {stdout_fd, stderr_fd};
    for (int k = 0; k < 2; k++) {
        const int32_t fd = given[k];
        if (fd == -1) continue;
        if (fd == -2) p->std[2] = p->std[1];
        else if (fd == -3) kova_sim_pipe_new(w, &c->kept[k], &p->std[k + 1], at);
        else p->std[k + 1] = kova_sim_desc(parent, fd);
        if (fd != -3) kova_sim_desc_hold(w, p->std[k + 1]);
    }
    p->pid = w->next_pid++;
    c->stop = (struct kova_stop){.until = UINT64_MAX, .world = w, .due = KOVA_CANCELLED};
    c->held = true;
    w->children = kova_resize(w->children, w->child_count + 1, sizeof *w->children, at);
    w->children[w->child_count++] = c;
    struct kova_turns *s = kova_sim_turns(w, at);
    s->groups++;
    struct kova_turn *turn = kova_alloc(sizeof *turn, at);
    turn->task = &c->task;
    kova_sim_join(s, turn, at);
    c->task.world = w;
    c->task.turn = turn;
    c->task.proc = p;
    kova_thread_go(kova_sim_child_main, c, at);
    return c;
}

// `os::child_wait` on a simulated world: waits, through `stop`, until child `c` ends, and
// gives how it ended, as on the real OS (`process.h`).
static uint8_t kova_sim_child_wait(struct kova_sim_child *c, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, const char *at) {
    struct kova_world *w = kova_sim_here(c->proc.world, at);
    if (!c->proc.ended && kova_stop_reason(stop) == KOVA_CANCELLED) return KOVA_CANCELLED;
    while (!c->proc.ended) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        kova_sim_wait_in(w, &c->waiting, &c->waiting_count, stop, "waits for a child that doesn't end", "give the child what it waits for, as the end of its standard input, or stop it, `child.signal(std::Signal.Terminate, io)`, or wait through an `io` that stops, `child->wait(io.within(2s))`", at);
    }
    *code = c->code;
    *signal_number = c->signal;
    return 0;
}

// `os::process_output` on a simulated world: `run`'s wait for child `c`, then what its pipes
// hold, without waiting for their end, which a program it started may hold.
static uint8_t kova_sim_child_output(struct kova_sim_child *c, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) {
    const uint8_t r = kova_sim_child_wait(c, stop, code, signal_number, at);
    if (r != 0) return r;
    struct kova_world *w = c->proc.world;
    kova_string *into[2] = {out, err};
    for (int k = 0; k < 2; k++) {
        struct kova_sim_pipe *pp = &w->pipes[w->opens[c->kept[k]].pipe];
        // An empty rest takes no offset: a pipe that never held a byte has a null buffer, and
        // null plus even zero is undefined before C2y.
        const size_t left = pp->data.f_count - pp->pos;
        const kova_string held = {left == 0 ? NULL : (const uint8_t *)pp->data.f_items + pp->pos, left, 0};
        kova_drop_string(into[k]);
        *into[k] = kova_clone_string(held, at);
        pp->pos = pp->data.f_count = 0;
        kova_sim_desc_drop(w, c->kept[k]);
        c->kept[k] = -1;
    }
    return 0;
}

// `os::child_signal` on a simulated world: as `testing::signal` reaches the world's own,
// every `std::Stop.on` the child's tasks made that lists the signal is requested; with none,
// one the OS ignores by default is nothing (`kova_signal_ignored_by_default`), and any other
// ends the child, killed by it, its `io` stopped. One that has ended takes it as nothing.
static uint8_t kova_sim_child_signal(struct kova_sim_child *c, uint8_t number, const char *at) {
    struct kova_world *w = kova_sim_change(c->proc.world, at);
    if (w == NULL) return KOVA_CANCELLED;
    if (c->proc.ended) return 0;
    const int requested = kova_signals_request_sim(w, &c->proc, number);
    if (requested == 0 && !kova_signal_ignored_by_default(number)) kova_sim_child_ends(c, 0, number);
    return 0;
}

// `os::child_drop` on a simulated world: a child still running, unless detached, is ended by
// `SIGKILL`; its record is freed once its task has ended too.
static void kova_sim_child_drop(struct kova_sim_child *c, const char *at) {
    struct kova_world *w = kova_sim_here(c->proc.world, at);
    if (!c->proc.ended && !c->detached) kova_sim_child_ends(c, 0, KOVA_SIM_KILL);
    for (int k = 0; k < 2; k++) {
        kova_sim_desc_drop(w, c->kept[k]);
        c->kept[k] = -1;
    }
    c->held = false;
    if (c->done) kova_sim_child_free(c);
}

// The world `w` is dropped: every child still running is ended by `SIGKILL`, as the end of
// the test ends what it started, and the test waits for their tasks to end; then the turns
// they held end. A `process::Child` still held panics: it would outlive its world.
static void kova_sim_children_end(struct kova_world *w, const char *at) {
    for (size_t i = 0; i < w->child_count; i++) {
        if (w->children[i]->held) kova_panic("a testing::World is dropped while a process::Child it started is still held: let the child go out of scope first, or start it through an `io` that outlives it", at);
    }
    // Each is held here until its task has ended, so none is freed while this waits on it.
    for (size_t i = 0; i < w->child_count; i++) {
        struct kova_sim_child *c = w->children[i];
        c->held = true;
        if (!c->proc.ended) kova_sim_child_ends(c, 0, KOVA_SIM_KILL);
    }
    for (size_t i = 0; i < w->child_count; i++) {
        struct kova_sim_child *c = w->children[i];
        while (!c->done) kova_sim_wait_in(w, &c->waiting, &c->waiting_count, NULL, "waits, as its testing::World is dropped, for a child it ended to end", "make the child's program end once its `io` has stopped, as every call through it then fails", at);
    }
    while (w->child_count > 0) kova_sim_child_free(w->children[0]);
    if (w->turns != NULL && w->turns->groups == 0) kova_sim_turns_end(w);
}

// `os::sim_set_program(world, path, program, runner)`: a file at `path` on the world's disk,
// `0o755`, made where missing, with its directory and each above it, whose program is
// `program`, which it takes ownership of, run through `runner`. Gives 0, or the failure, as
// `fs::FileWriter.open` and `fs::mkdir` fail.
KOVA_RT uint8_t kova_native_os_sim_set_program(void *world, const kova_string *path, struct SimProgram *program, kova_sim_runner runner, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    w->runner = runner;
    size_t slash = path->len;
    while (slash > 0 && path->ptr[slash - 1] != '/') slash--;
    while (slash > 1 && path->ptr[slash - 1] == '/') slash--;
    uint8_t failure = slash > 1 ? kova_native_os_sim_mkdir(w, &(kova_string){path->ptr, slash, 0}, 0777, at) : 0;
    int32_t fd = -1;
    if (failure == 0) {
        fd = kova_native_os_sim_open(w, path, 1, 0666, at);
        if (fd < 0) failure = (uint8_t)-fd;
    }
    if (failure != 0) {
        free(program);
        return failure;
    }
    struct kova_sim_node *n = &w->nodes[w->opens[fd - 3].node];
    n->mode = 0755;
    n->program = kova_alloc(sizeof *n->program, at);
    *n->program = (struct kova_sim_program){.refs = 1, .cell = program};
    kova_sim_desc_drop(w, fd - 3);
    return 0;
}

// `os::sim_process_arg(proc, i, mut arg)`: argument `i` of the child, the program as given
// first, into `*out`, and true; false past the last.
KOVA_RT bool kova_os_sim_process_arg(void *proc, size_t i, kova_string *out, const char *at) {
    const struct kova_sim_child *c = proc;
    if (i >= c->arg_count) return false;
    kova_drop_string(out);
    *out = kova_clone_string(c->args[i], at);
    return true;
}
