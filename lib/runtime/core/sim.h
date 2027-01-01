// The world of a `testing::World`, which its `state` field
// points to: a disk, its standard streams, an environment, the files open on it, its pipes
// and the programs a test put there, all in memory, so nothing reaches the OS. The disk is a
// tree of nodes, as a Linux file system's inodes: a directory's entries give each name the
// node it refers to, a link holds its target, followed as Linux follows one, and a file open
// on the disk refers to its node, so one removed or renamed while open is still read and
// written, as on Linux. An open is a description, as Linux's open file description: a file
// of the disk, an end of a pipe, or the terminal. A file's number is 3 past its
// description's place in `opens`, never reused: 0, 1 and 2 are the standard streams of the
// process whose task runs, as on the OS (`struct kova_sim_proc`).
struct kova_sim_entry {
    kova_string name;
    size_t node;
};

// The callback type from `os::sim_set_program`, a `c fn` and so called as C's own, with a cell C does not read.
struct SimProgram;
struct kova_io_words { void *world, *stop; };
struct kova_sim_child_io { struct kova_io_words root; };
typedef uint8_t (*kova_sim_runner)(struct SimProgram *program, const struct kova_sim_child_io *io, uint8_t *proc);

// The function cell from `testing::set_program`, held by its file and by each child
// still running it. Only the task whose turn it is changes the count.
struct kova_sim_program {
    size_t refs;
    struct SimProgram *cell;
};

// A file's bytes on the disk, stored sparse, as a Linux file system stores a file: its size,
// and its pages of `KOVA_SIM_PAGE` bytes, each made when a byte of it is first written, found
// by number in a tree of `KOVA_SIM_FAN` ways, as a CPU's page table maps memory. A page never
// written, or let go by a cut, is a hole that reads as zeros and holds no memory. So a byte
// written far past the end costs a page and the few nodes above it, a size set far past it
// nothing, and a write, a read or an append costs the same anywhere in a file of any size and
// any order of writes: a walk down a tree at most 9 levels deep for a size up to `i64.MAX`.
#define KOVA_SIM_PAGE ((uint64_t)4096)
#define KOVA_SIM_FAN_BITS 6
#define KOVA_SIM_FAN ((size_t)1 << KOVA_SIM_FAN_BITS)

// One reference from the node and one per live mapping. A mapping can
// outlive even its world, and can drop outside the simulator's turn.
KOVA_FN void kova_sim_mapping_drop(size_t *refs) {
    if (refs && __atomic_sub_fetch(refs, 1, __ATOMIC_ACQ_REL) == 0) free(refs);
}

struct kova_sim_file {
    size_t *mapping_refs;
    uint64_t size;
    // Of `height` 0, page 0 itself, or NULL; of `height` h, an array of `KOVA_SIM_FAN` trees of
    // height h - 1, the k-th holding pages `k * FAN^(h-1)` on, or NULL where all are holes. The
    // tree is as high as the highest page written needs.
    void *root;
    unsigned height;
};

KOVA_FN void kova_sim_pages_free(void *tree, unsigned height) {
    if (tree != NULL && height > 0) {
        void **slots = tree;
        for (size_t i = 0; i < KOVA_SIM_FAN; i++) kova_sim_pages_free(slots[i], height - 1);
    }
    free(tree);
}

KOVA_FN void kova_sim_file_free(struct kova_sim_file *f) {
    kova_sim_pages_free(f->root, f->height);
    kova_sim_mapping_drop(f->mapping_refs);
    *f = (struct kova_sim_file){0};
}

// Page `page` of `f`, or NULL for a hole.
KOVA_FN uint8_t *kova_sim_file_page(const struct kova_sim_file *f, uint64_t page) {
    if (page >> (KOVA_SIM_FAN_BITS * f->height) != 0) return NULL;
    void *tree = f->root;
    for (unsigned h = f->height; h > 0 && tree != NULL; h--) {
        tree = ((void **)tree)[(page >> (KOVA_SIM_FAN_BITS * (h - 1))) & (KOVA_SIM_FAN - 1)];
    }
    return tree;
}

// Page `page` of `f`, made of zeros where it was a hole, the tree raised to reach it.
KOVA_FN uint8_t *kova_sim_file_page_made(struct kova_sim_file *f, uint64_t page, const char *at) {
    for (; page >> (KOVA_SIM_FAN_BITS * f->height) != 0; f->height++) {
        if (f->root == NULL) continue;
        void **top = kova_alloc(KOVA_SIM_FAN * sizeof(void *), at);
        memset(top, 0, KOVA_SIM_FAN * sizeof(void *));
        top[0] = f->root;
        f->root = top;
    }
    void **slot = &f->root;
    for (unsigned h = f->height;; h--) {
        if (*slot == NULL) {
            const size_t bytes = h == 0 ? KOVA_SIM_PAGE : KOVA_SIM_FAN * sizeof(void *);
            *slot = kova_alloc(bytes, at);
            memset(*slot, 0, bytes);
        }
        if (h == 0) return *slot;
        slot = &((void **)*slot)[(page >> (KOVA_SIM_FAN_BITS * (h - 1))) & (KOVA_SIM_FAN - 1)];
    }
}

// The bytes of `f` from `offset`, at most `count`, into `items`, zeros where a hole is: how
// many, fewer than `count` only at its end.
KOVA_FN size_t kova_sim_file_get(const struct kova_sim_file *f, uint64_t offset, uint8_t *items, size_t count) {
    if (offset >= f->size) return 0;
    const size_t n = f->size - offset < count ? (size_t)(f->size - offset) : count;
    for (size_t done = 0; done < n;) {
        const uint64_t in = (offset + done) % KOVA_SIM_PAGE;
        const size_t part = KOVA_SIM_PAGE - in < n - done ? (size_t)(KOVA_SIM_PAGE - in) : n - done;
        const uint8_t *page = kova_sim_file_page(f, (offset + done) / KOVA_SIM_PAGE);
        if (page == NULL) memset(items + done, 0, part);
        else memcpy(items + done, page + in, part);
        done += part;
    }
    return n;
}

KOVA_FN void kova_sim_file_writable(const struct kova_sim_file *f) {
    if (f->mapping_refs && __atomic_load_n(f->mapping_refs, __ATOMIC_ACQUIRE) > 1)
        kova_panic("cannot change a mapped file: drop all its mappings first", "a file on the simulated disk");
}

// Writes `count` bytes at `offset` of `f`, which grows to hold them.
KOVA_FN void kova_sim_file_put(struct kova_sim_file *f, uint64_t offset, const uint8_t *items, size_t count, const char *at) {
    kova_sim_file_writable(f);
    for (size_t done = 0; done < count;) {
        const uint64_t in = (offset + done) % KOVA_SIM_PAGE;
        const size_t part = KOVA_SIM_PAGE - in < count - done ? (size_t)(KOVA_SIM_PAGE - in) : count - done;
        memcpy(kova_sim_file_page_made(f, (offset + done) / KOVA_SIM_PAGE, at) + in, items + done, part);
        done += part;
    }
    if (count > 0 && offset + count > f->size) f->size = offset + count;
}

// Lets go of the pages of `*tree`, of `height`, from its `keep`-th on; NULL where none is left.
KOVA_FN void kova_sim_pages_cut(void **tree, unsigned height, uint64_t keep) {
    if (*tree == NULL) return;
    if (keep == 0) {
        kova_sim_pages_free(*tree, height);
        *tree = NULL;
        return;
    }
    if (height == 0) return;
    void **slots = *tree;
    const uint64_t span = (uint64_t)1 << (KOVA_SIM_FAN_BITS * (height - 1));
    bool empty = true;
    for (size_t i = 0; i < KOVA_SIM_FAN; i++) {
        if (keep < (i + 1) * span) kova_sim_pages_cut(&slots[i], height - 1, keep > i * span ? keep - i * span : 0);
        empty = empty && slots[i] == NULL;
    }
    if (empty) {
        free(slots);
        *tree = NULL;
    }
}

// Sets the size of `f`: a longer file reads as zeros past what it held, a hole; a shorter one
// lets go of the pages past its end and zeros the rest of the page it cuts, so that the file
// grown again reads zeros there.
KOVA_FN void kova_sim_file_set_size(struct kova_sim_file *f, uint64_t size) {
    if (size == f->size) return;
    kova_sim_file_writable(f);
    if (size < f->size) {
        const uint64_t keep = (size + KOVA_SIM_PAGE - 1) / KOVA_SIM_PAGE;
        kova_sim_pages_cut(&f->root, f->height, keep);
        uint8_t *last = size % KOVA_SIM_PAGE == 0 ? NULL : kova_sim_file_page(f, size / KOVA_SIM_PAGE);
        if (last != NULL) memset(last + size % KOVA_SIM_PAGE, 0, KOVA_SIM_PAGE - size % KOVA_SIM_PAGE);
        // Lower the tree to what the pages kept need.
        if (f->root == NULL) f->height = 0;
        for (; f->height > 0 && keep <= (uint64_t)1 << (KOVA_SIM_FAN_BITS * (f->height - 1)); f->height--) {
            void **top = f->root;
            f->root = top[0];
            free(top);
        }
    }
    f->size = size;
}

// A file, a directory or a link of the disk, numbered by its place in `nodes`, never reused: 0 is
// `/`, 1 the working directory, `KOVA_SIM_CWD`, and 2 `/tmp` (`kova_os_sim_new`).
struct kova_sim_node {
    // 1 a file, 2 a directory, 3 a link, as `kova_os_kind` numbers them.
    uint8_t kind;
    // A fixture cannot be unlinked, moved or made writable, even by the world's one user.
    bool fixture;
    // Its permission bits: the owner's are enforced, as for the one user of the world.
    uint32_t mode;
    // How many names it has, 0 once removed, and how many opens refer to it: a file with
    // neither has its bytes freed.
    size_t names;
    size_t opens;
    // A directory's: the directory it is in, `/`'s itself, and its entries in the order of
    // their names' bytes.
    size_t parent;
    struct kova_sim_entry *entries;
    size_t entry_count, entry_capacity;
    // A file's bytes; a link's target.
    struct kova_sim_file file;
    struct kova_bytes target;
    // Its modification time, `fs::Stat.mtime`, from the world's calendar clock: seconds from
    // 1970 and the nanoseconds past them, set when it is made, a file's at each write and
    // truncation, a directory's as an entry is added or taken out, as the OS keeps a file's.
    int64_t mtime_seconds;
    uint32_t mtime_nanos;
    // A file's program, what `testing::set_program` put there last, which a child started
    // from it runs (`sim_process.h`); NULL for none.
    struct kova_sim_program *program;
};

// What a description is: a file of the disk, the read or the write end of a pipe, or the
// terminal, `/dev/tty` (`testing::set_terminal`).
#define KOVA_SIM_FILE 0
#define KOVA_SIM_PIPE_READ 1
#define KOVA_SIM_PIPE_WRITE 2
#define KOVA_SIM_TERMINAL 3

// What a standard stream of a process refers to besides a description of `opens`, by its
// place: the null device, or one of the world's own standard streams, which `set_stdin`
// fills and `testing::stdout` and `testing::stderr` read.
#define KOVA_SIM_NULL (-1)
#define KOVA_SIM_IN (-2)
#define KOVA_SIM_OUT (-3)
#define KOVA_SIM_ERR (-4)

// A description (see `kova_world`): its kind, a file's node and position, a pipe's place in
// `pipes`, and its name, which names it in a panic: a file's path as it was opened,
// absolute and clean. `refs` counts the file numbers and the standard streams of processes
// that refer to it: 0 once each is closed.
struct kova_sim_open {
    uint8_t kind;
    size_t node;
    size_t pos;
    size_t refs;
    bool append;
    size_t pipe;
    kova_string name;
};

// A pipe: the bytes written to its write end that its read end hasn't read, from `pos`, the
// places of its two ends in `opens`, and the tasks that wait to read it.
struct kova_sim_pipe {
    struct kova_bytes data;
    size_t pos;
    size_t reader;
    size_t writer;
    struct kova_turn **waiting;
    size_t waiting_count;
};

struct kova_sim_var {
    kova_string name;
    kova_string value;
};

// A process of the world, its own view of it: the world's own, the test's (`root`), or a
// child's, a program `testing::set_program` put on the disk, run as a task of the world
// (`struct kova_sim_child`, `sim_process.h`). Each task of the world is of one: its record's
// `proc`, given on to the tasks it spawns (`kova_sim_proc_now`).
struct kova_sim_proc {
    struct kova_world *world;
    struct kova_sim_child *child; // NULL for the test's own process
    // Its standard input, output and error: a description's place in `opens`, which it holds
    // a reference to, or `KOVA_SIM_NULL`, `KOVA_SIM_IN`, `KOVA_SIM_OUT` or `KOVA_SIM_ERR`.
    int32_t std[3];
    // Its environment, in the order each variable was first set.
    struct kova_sim_var *vars;
    size_t var_count;
    // Its working directory: its node, and its path, absolute and clean.
    size_t cwd;
    kova_string cwd_path;
    uint32_t pid;
    // It has ended: a call of its that changes the world fails from then on, as a child's
    // killed while its program's task still runs (`kova_sim_change`, `sim_process.h`).
    bool ended;
};

struct kova_world {
    // Its number, from 1, which no other world has: what a `std::Stop` keeps of the world it
    // was made in (`stop.h`), as a dropped world's address may be another's.
    uint64_t id;
    uint64_t seed;
    size_t cpu_parallelism;
    // Separate SplitMix64 states: bytes and temp names cannot consume a turn's draw.
    uint64_t turn_rng, byte_rng, temp_rng;
    // The task whose turn it is, its `kova_task_now`'s `kova_task_id`: the one that made the
    // world, until a group on it starts a task (see `kova_sim_here`). An id, not an address:
    // a task that ended may leave its record to another. Written under the turns' lock by the
    // task that passes the turn, and read relaxed: the task whose turn it is was given it under
    // that lock, and any other task reads an id that isn't its own, as only a task's own pass,
    // which it reads after, ever wrote its id away.
    uint64_t holder;
    // While a group on it has tasks, their turns (`turns.h`), whose `kova_sim_turn` every call
    // through the world is a switch point of, and `kova_sim_sleep` a sleep: NULL otherwise.
    struct kova_turns *turns;
    // Its fake clock, in nanoseconds from 0: it moves only when every task waits and one
    // sleeps, to the earliest time one sleeps until.
    uint64_t clock;
    // Its calendar clock, `time::now(io)`: `wall_seconds` from 1970 and `wall_nanos` past
    // them when the fake clock read `wall_at`, and on from there as the fake clock moves.
    // It starts at `KOVA_SIM_START` with the fake clock at 0; `testing::set_now` sets it.
    int64_t wall_seconds;
    uint32_t wall_nanos;
    uint64_t wall_at;
    struct kova_sim_node *nodes;
    size_t node_count, node_capacity;
    struct kova_sim_open *opens;
    size_t open_count;
    size_t walks; // walks with directories still open
    struct kova_sim_pipe *pipes;
    size_t pipe_count;
    // The process of the test, whose standard streams are the world's.
    struct kova_sim_proc root;
    // Standard input, which `testing::set_stdin` sets, read from `in_pos` on.
    struct kova_bytes in;
    size_t in_pos;
    struct kova_bytes out;
    struct kova_bytes err;
    // Under `testing::set_terminal`, its standard streams and `/dev/tty` are one terminal of
    // this size: what is typed is `in`, what is shown `out`; `raw` counts the `tty::Raw`
    // held on it.
    bool terminal;
    uint16_t columns;
    uint16_t rows;
    int raw;
    // What runs a program of the disk's (`testing.kova`'s `run_program`), and the pid
    // the next child takes.
    kova_sim_runner runner;
    uint32_t next_pid;
    // The children whose records live: started and not yet both ended and let go of.
    struct kova_sim_child **children;
    size_t child_count;
    // Its network, `net.h`'s, made at its first socket: freed with the world by
    // `kova_sim_net_free`, which panics while a socket of it is still open.
    void *net;
};

// Defined by `turns.h`, `net.h` and `sim_process.h`, after the world's other functions.
static void kova_sim_turn(struct kova_world *w, const char *at);
static void kova_sim_net_free(struct kova_world *w, const char *at);
static void kova_sim_children_end(struct kova_world *w, const char *at);
static int64_t kova_sim_desc_get(struct kova_world *w, const void *stop, int32_t d, uint8_t *items, size_t count, const char *at);
static void kova_sim_desc_drop(struct kova_world *w, int32_t d);
static void kova_sim_proc_free(struct kova_sim_proc *p);

// The simulated world whose turns the thread runs in: that of a task's own thread, and the
// root's while the turns last; NULL elsewhere. A wait that names no `io`, such as a
// mutex wait, finds its world here.
#define kova_sim_now (kova_state_here()->sim_now)

// The world the thread's task made last, which it holds until a group on it starts a task:
// a `std::Stop` requested by a test's body counts on its clock (`turns.h`,
// `kova_stop_requester`). NULL once that world is dropped.
#define kova_sim_held (kova_state_here()->sim_held)

// The worlds made so far, which numbers each.
KOVA_STATE uint64_t kova_sim_worlds;

// The ids given out to tasks and to native lock holders outside a task.
KOVA_STATE uint64_t kova_task_ids;

KOVA_FN uint64_t kova_task_id_new(void) {
    return __atomic_add_fetch(&kova_task_ids, 1, __ATOMIC_RELAXED);
}

// Native callers outside tasks need distinct ids even if a later thread
// reuses a TLS address. Use the same sequence as for task records.
KOVA_FN uint64_t kova_root_id(struct kova_thread_state *state) {
    if (state->root_id == 0) state->root_id = kova_task_id_new();
    return state->root_id;
}

// The number of `task`, a `struct kova_task`, from 1, which no other task has: given at its
// first use, so a spawn that never touches a world pays nothing for it; 0 for NULL, a thread
// outside every task. The running task asks for its own, and the turns for the one they
// pass to while it waits.
KOVA_FN uint64_t kova_task_id(void *task) {
    struct kova_task *t = task;
    if (t == NULL) return 0;
    uint64_t id = __atomic_load_n(&t->id, __ATOMIC_RELAXED);
    if (__builtin_expect(id != 0, 1)) return id;
    const uint64_t fresh = kova_task_id_new();
    return __atomic_compare_exchange_n(&t->id, &id, fresh, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED) ? fresh : id;
}

// The working directory of every simulated world, `testing::SIMULATED_CWD`, which
// `fs::cwd` gives, node 1.
#define KOVA_SIM_CWD "/work"
// The world's umask, the usual one: what it takes off the permission bits a call makes a
// file or a directory with.
#define KOVA_SIM_UMASK 0022
// `kova_sim_walk_on`'s `make`, with the permission bits of each directory it makes.
#define KOVA_SIM_MAKE 01000000u

// The `PATH` every simulated world starts with, `testing::SIMULATED_PATH`.
#define KOVA_SIM_PATH "/usr/bin:/bin"

// The calendar time every simulated world starts at, `testing::simulated_start()`,
// 2026-01-01T00:00:00Z, in seconds from 1970-01-01T00:00:00Z.
#define KOVA_SIM_START INT64_C(1767225600)

// The world's calendar clock, `time::now(io)` (`clock.h`, `kova_os_wall`): what it was set
// to plus the span its fake clock has moved since, whole seconds from 1970 into `*seconds`,
// the nanoseconds past them the result; not checked against `std::Timestamp`'s range.
KOVA_FN uint32_t kova_sim_wall(const struct kova_world *w, int64_t *seconds) {
    const uint64_t nanos = w->wall_nanos + (w->clock - w->wall_at);
    *seconds = w->wall_seconds + (int64_t)(nanos / 1000000000u);
    return (uint32_t)(nanos % 1000000000u);
}

// Sets the modification time of the node `node` to the calendar clock's time now.
KOVA_FN void kova_sim_touch(struct kova_world *w, size_t node) {
    w->nodes[node].mtime_nanos = kova_sim_wall(w, &w->nodes[node].mtime_seconds);
}

KOVA_FN void kova_sim_program_drop(struct kova_sim_program *program) {
    if (program == NULL || --program->refs != 0) return;
    free(program->cell);
    free(program);
}

// Changing a file's contents replaces its program for new starts. A child already
// started keeps its reference until its function returns.
KOVA_FN void kova_sim_file_changed(struct kova_world *w, size_t node) {
    kova_sim_program_drop(w->nodes[node].program);
    w->nodes[node].program = NULL;
    kova_sim_touch(w, node);
}

// A new node of the world's disk, of `kind`, with `mode`, in the directory `parent` (a
// directory's), and no name yet, made now: its number.
KOVA_FN size_t kova_sim_node_new(struct kova_world *w, uint8_t kind, uint32_t mode, size_t parent, const char *at) {
    if (w->node_count == w->node_capacity) {
        w->node_capacity = w->node_capacity == 0 ? 8 : w->node_capacity * 2;
        w->nodes = kova_resize(w->nodes, w->node_capacity, sizeof *w->nodes, at);
    }
    w->nodes[w->node_count] = (struct kova_sim_node){.kind = kind, .mode = mode, .parent = parent};
    kova_sim_touch(w, w->node_count);
    return w->node_count++;
}

// The place of the entry `name` in the directory `d`, or of the first after it, where a new
// entry of that name goes, into `*k`; whether it is there.
KOVA_FN bool kova_sim_find(const struct kova_sim_node *d, kova_string name, size_t *k) {
    size_t lo = 0, hi = d->entry_count;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        if (kova_cmp_string(d->entries[mid].name, name) < 0) lo = mid + 1;
        else hi = mid;
    }
    *k = lo;
    return lo < d->entry_count && kova_eq_string(d->entries[lo].name, name);
}

// Gives the node `node` the name `name`, a copy, in the directory `dir`, where it has none,
// which changes `dir` now.
KOVA_FN void kova_sim_link(struct kova_world *w, size_t dir, kova_string name, size_t node, const char *at) {
    struct kova_sim_node *d = &w->nodes[dir];
    size_t k;
    kova_sim_find(d, name, &k);
    if (d->entry_count == d->entry_capacity) {
        d->entry_capacity = d->entry_capacity == 0 ? 4 : d->entry_capacity * 2;
        d->entries = kova_resize(d->entries, d->entry_capacity, sizeof *d->entries, at);
    }
    memmove(d->entries + k + 1, d->entries + k, (d->entry_count - k) * sizeof *d->entries);
    d->entries[k] = (struct kova_sim_entry){kova_clone_string(name, at), node};
    d->entry_count++;
    kova_sim_touch(w, dir);
    w->nodes[node].names++;
    if (w->nodes[node].kind == 2) w->nodes[node].parent = dir;
}

// Frees what the node `node` holds once nothing refers to it: no name and no open.
KOVA_FN void kova_sim_release(struct kova_world *w, size_t node) {
    struct kova_sim_node *n = &w->nodes[node];
    if (n->names > 0 || n->opens > 0) return;
    kova_sim_program_drop(n->program);
    n->program = NULL;
    kova_sim_file_free(&n->file);
    kova_bytes_free(n->target);
    n->target = (struct kova_bytes){0};
    free(n->entries);
    n->entries = NULL;
    n->entry_count = n->entry_capacity = 0;
}

// Takes the entry at place `k` out of the directory `dir`, which changes it now, and with it a
// name of its node.
KOVA_FN void kova_sim_unlink(struct kova_world *w, size_t dir, size_t k) {
    struct kova_sim_node *d = &w->nodes[dir];
    const size_t node = d->entries[k].node;
    kova_drop_string(&d->entries[k].name);
    memmove(d->entries + k, d->entries + k + 1, (d->entry_count - k - 1) * sizeof *d->entries);
    d->entry_count--;
    kova_sim_touch(w, dir);
    w->nodes[node].names--;
    kova_sim_release(w, node);
}

// This program's process id in every simulated world, `process::pid(io)`: a fixed number,
// the same every run; a child's is the next after the last.
#define KOVA_SIM_PID 100

// The next number of a seeded stream: SplitMix64.
KOVA_FN uint64_t kova_sim_next(uint64_t *state) {
    uint64_t z = (*state += 0x9E3779B97F4A7C15u);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9u;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBu;
    return z ^ (z >> 31);
}

// `os::sim_new(seed)`: an empty world, whose disk holds `/`, the working directory and
// `/tmp`, each empty, made as under its umask, `/tmp` as on Linux, and whose
// environment holds `PATH`, `KOVA_SIM_PATH`.
KOVA_RT void *kova_os_sim_new(uint64_t seed, const char *at) {
#ifdef KOVA_SYS_NO_WORLD
    kova_panic("a browser has no `testing::World`", at);
#endif
    struct kova_world *w = kova_alloc(sizeof *w, at);
    *w = (struct kova_world){0};
    w->id = __atomic_add_fetch(&kova_sim_worlds, 1, __ATOMIC_RELAXED);
    w->seed = seed;
    w->cpu_parallelism = 3;
    // Domain tags: "turns", "bytes", "tmp". Mix the tagged root once per stream.
    uint64_t turns = seed ^ UINT64_C(0x7475726e73);
    uint64_t bytes = seed ^ UINT64_C(0x6279746573);
    uint64_t temp = seed ^ UINT64_C(0x746d70);
    w->turn_rng = kova_sim_next(&turns);
    w->byte_rng = kova_sim_next(&bytes);
    w->temp_rng = kova_sim_next(&temp);
    w->wall_seconds = KOVA_SIM_START;
    w->holder = kova_task_id(kova_task_now);
    const size_t root = kova_sim_node_new(w, 2, 0755, 0, at);
    w->nodes[root].names = 1;
    kova_sim_link(w, root, KOVA_STRING(&KOVA_SIM_CWD[1], sizeof KOVA_SIM_CWD - 2), kova_sim_node_new(w, 2, 0755, root, at), at);
    kova_sim_link(w, root, KOVA_STRING("tmp", 3), kova_sim_node_new(w, 2, 01777, root, at), at);
    struct kova_sim_proc *r = &w->root;
    *r = (struct kova_sim_proc){.world = w, .std = {KOVA_SIM_IN, KOVA_SIM_OUT, KOVA_SIM_ERR}, .cwd = 1, .pid = KOVA_SIM_PID};
    r->cwd_path = kova_clone_string(KOVA_STRING(KOVA_SIM_CWD, sizeof KOVA_SIM_CWD - 1), at);
    r->vars = kova_alloc(sizeof *r->vars, at);
    r->vars[0] = (struct kova_sim_var){kova_clone_string(KOVA_STRING("PATH", 4), at), kova_clone_string(KOVA_STRING(KOVA_SIM_PATH, sizeof KOVA_SIM_PATH - 1), at)};
    r->var_count = 1;
    w->next_pid = KOVA_SIM_PID + 1;
    kova_sim_held = w;
    return w;
}

// `os::real(world)`: whether the world is the real OS's, nowhere.
KOVA_RT bool kova_os_real(void *world, const char *at) {
    (void)at;
    return world == NULL;
}

// The world, used by the task whose turn it is: one of the tasks of the groups on it, or
// the task that made it. Another, a task of a group on a real `io` or `cpu`, or of another
// world, given it as a `std::Io` or through a file, would change it on a thread of its own,
// in an order no seed decides. This restriction is provisional. A task tells, wherever
// it runs, as a thread waiting for a group runs tasks of the pool. Every use of a world comes
// through here, so where a system has none (`KOVA_SYS_NO_WORLD`), the rest is in no program.
KOVA_FN struct kova_world *kova_sim_mine(void *world, const char *at) {
#ifdef KOVA_SYS_NO_WORLD
    kova_panic("a browser has no `testing::World`", at);
#endif
    struct kova_world *w = world;
    if (__builtin_expect(__atomic_load_n(&w->holder, __ATOMIC_RELAXED) != kova_task_id(kova_task_now), 0)) kova_panic("a testing::World is used by a task that runs outside its seeded turns, as a task of a `taskgroup` on a real `io` or `cpu`: run the task in a block on that `io`, or make the world in the task, `testing::World.new(seed)`", at);
    return w;
}

// A configuration change, not a switch point.
KOVA_RT void kova_os_sim_set_parallelism(void *world, size_t n, const char *at) {
    if (n == 0) kova_panic("sim.set_parallelism requires a positive CPU count", at);
    kova_sim_mine(world, at)->cpu_parallelism = n;
}

// The process whose task runs, of world `w`: the task's own, given it as it was spawned or
// started (`kova_os_sim_start`), else the world's, the test's.
KOVA_FN struct kova_sim_proc *kova_sim_proc_now(struct kova_world *w) {
    const struct kova_task *t = kova_task_now;
    if (t != NULL && t->proc != NULL && ((struct kova_sim_proc *)t->proc)->world == w) return t->proc;
    return &w->root;
}

// The world, used as `kova_sim_mine` checks, at a switch point: every call through it is one,
// where its seeded generator picks the task whose turn is next, while a group on it has
// tasks (`turns.h`).
KOVA_FN struct kova_world *kova_sim_here(void *world, const char *at) {
    struct kova_world *w = kova_sim_mine(world, at);
    if (w->turns != NULL) kova_sim_turn(w, at);
    return w;
}

// The world at the switch point of a call that changes it, on the disk, a pipe or another
// process: NULL where the process whose task runs has ended, as a kill can land while its task
// waits there for its turn. The call then changes nothing and fails `Cancelled`, as on Linux a
// call in flight at `SIGKILL` completes before the process dies or not at all, both before
// its parent can reap it; the task runs on until its stopped `io` unwinds it. A call that
// reads its `io`'s stop after the switch needs no more: a killed child's is stopped.
KOVA_FN struct kova_world *kova_sim_change(void *world, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    return kova_sim_proc_now(w)->ended ? NULL : w;
}

// `os::sim_start(world, job)`: starts the task, a record the compiler writes for a `spawn`
// line, in the world's turns, on a thread of its own that runs only in its turn. A spawn is
// no switch point.
KOVA_RT void kova_os_sim_start(void *world, void *job, const char *at) {
    struct kova_task *t = job;
    t->world = kova_sim_mine(world, at);
    t->proc = kova_sim_proc_now(t->world);
    kova_os_task_thread(job, at);
}

// `os::sim_turn(world)`: a switch point that does nothing else, for a call through the
// world that changes nothing in memory, as a file's `sync`.
KOVA_RT void kova_os_sim_turn(void *world, const char *at) {
    kova_sim_here(world, at);
}

// One switch point per nonempty simulated fill; no fallback for live OS failure.
KOVA_RT void kova_native_os_fill_entropy(void *world, const struct kova_native_mut_bytes *bytes, const char *at) {
    uint8_t *items = bytes->items;
    size_t count = bytes->count;
    if (count == 0) return;
    if (world == NULL) {
        const kova_sys_error e = kova_sys_entropy(items, count);
        if (e == 0) return;
        const char *call = kova_sys_entropy_call();
        char reason[320];
        snprintf(reason, sizeof reason, "random::fill got nothing from the system's secure generator: %s failed: %s; a sandbox may refuse the call: allow %s in it", call, kova_failure_text(kova_os_failure(e)), call);
        kova_panic(reason, at);
    }
    struct kova_world *w = kova_sim_here(world, at);
    while (count != 0) {
        uint64_t bits = kova_sim_next(&w->byte_rng);
        size_t k = count < 8 ? count : 8;
        for (size_t i = 0; i < k; i++, bits >>= 8) *items++ = (uint8_t)bits;
        count -= k;
    }
}

// `os::sim_drop(world)`: frees the world, which panics while a file opened on it is still
// open: the file would outlive the world it means something in.
KOVA_RT void kova_os_sim_drop(void *world, const char *at) {
    struct kova_world *w = kova_sim_mine(world, at);
    kova_sim_children_end(w, at);
    if (kova_sim_held == w) kova_sim_held = NULL;
    for (size_t i = 0; i < w->open_count; i++) {
        if (w->opens[i].refs == 0) continue;
        const kova_string name = w->opens[i].name;
        struct kova_bytes reason = {0};
        kova_puts(&reason, "a testing::World is dropped while a file it opened, \"");
        kova_put(&reason, name.ptr, name.len);
        kova_puts(&reason, "\", is still open: open a file through an `io` that outlives it, or let the file go out of scope first");
        kova_putc(&reason, 0);
        kova_panic(reason.f_items, at);
    }
    if (w->walks != 0) kova_panic("a testing::World is dropped while a directory walk is still open: let the walk go out of scope before its `io`", at);
    if (w->net != NULL) kova_sim_net_free(w, at);
    for (size_t i = 0; i < w->node_count; i++) {
        struct kova_sim_node *n = &w->nodes[i];
        for (size_t k = 0; k < n->entry_count; k++) kova_drop_string(&n->entries[k].name);
        free(n->entries);
        kova_sim_file_free(&n->file);
        kova_bytes_free(n->target);
        kova_sim_program_drop(n->program);
    }
    for (size_t i = 0; i < w->open_count; i++) kova_drop_string(&w->opens[i].name);
    for (size_t i = 0; i < w->pipe_count; i++) {
        kova_bytes_free(w->pipes[i].data);
        free(w->pipes[i].waiting);
    }
    kova_sim_proc_free(&w->root);
    free(w->nodes);
    free(w->opens);
    free(w->pipes);
    free(w->children);
    kova_bytes_free(w->in);
    kova_bytes_free(w->out);
    kova_bytes_free(w->err);
    free(w);
}

// `os::sim_printed(world, stream)`: a copy of all that was written to standard output
// (`stream` 1) or standard error (2), into `*out`, the result's home, which holds nothing yet.
KOVA_RT void kova_core_sim_printed(kova_string *out, void *world, int32_t stream, const char *at) {
    const struct kova_world *w = kova_sim_here(world, at);
    const struct kova_bytes *b = stream == 1 ? &w->out : &w->err;
    *out = kova_clone_string((kova_string){b->f_items, b->f_count, 0}, at);
}

// Process `p`'s environment, emptied.
KOVA_FN void kova_sim_vars_free(struct kova_sim_proc *p) {
    for (size_t i = 0; i < p->var_count; i++) {
        kova_drop_string(&p->vars[i].name);
        kova_drop_string(&p->vars[i].value);
    }
    free(p->vars);
    p->vars = NULL;
    p->var_count = 0;
}

// What process `p` holds, but its record: its environment and working directory.
static void kova_sim_proc_free(struct kova_sim_proc *p) {
    kova_sim_vars_free(p);
    kova_drop_string(&p->cwd_path);
}

// The variable `name` of process `p`, or NULL.
KOVA_FN struct kova_sim_var *kova_sim_find_var(struct kova_sim_proc *p, kova_string name) {
    for (size_t i = 0; i < p->var_count; i++) {
        if (kova_eq_string(p->vars[i].name, name)) return &p->vars[i];
    }
    return NULL;
}

// Sets process `p`'s variable `name` to `value`, both copied, or replaces its value.
KOVA_FN void kova_sim_set_var(struct kova_sim_proc *p, kova_string name, kova_string value, const char *at) {
    struct kova_sim_var *v = kova_sim_find_var(p, name);
    if (v == NULL) {
        p->vars = kova_resize(p->vars, p->var_count + 1, sizeof *p->vars, at);
        v = &p->vars[p->var_count++];
        v->name = kova_clone_string(name, at);
    } else kova_drop_string(&v->value);
    v->value = kova_clone_string(value, at);
}

// `os::sim_set_env(world, name, value)`: sets the variable of the process whose task runs,
// or replaces its value.
KOVA_RT void kova_native_os_sim_set_env(void *world, const kova_string *name, const kova_string *value, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    kova_sim_set_var(kova_sim_proc_now(w), *name, *value, at);
}

// `os::sim_has_env(world, name)`.
KOVA_RT bool kova_native_os_sim_has_env(void *world, const kova_string *name, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    return kova_sim_find_var(kova_sim_proc_now(w), *name) != NULL;
}

// `os::sim_env(world, name)`: a copy of the variable's value, empty when it isn't set, into
// `*out`, the result's home, which holds nothing yet, as `os::env`'s. No switch point:
// `env::get` reaches it after `os::sim_has_env`, its one.
KOVA_RT void kova_native_os_sim_env_into(kova_string *out, void *world, const kova_string *name, const char *at) {
    struct kova_world *w = kova_sim_mine(world, at);
    const struct kova_sim_var *v = kova_sim_find_var(kova_sim_proc_now(w), *name);
    *out = kova_clone_string(v == NULL ? KOVA_STRING("", 0) : v->value, at);
}

// `os::env_at(world, i, mut name, mut value)`: the `i`-th entry of the real OS's `environ`
// for `NULL`, as `kova_env` reads it, else of the world's variables, in the order each was
// first set, copied into `*name` and `*value`, and 0; 1 for an entry of `environ` without
// `=` or with an empty name, which no name reads; 2 past the last. A switch point at the
// first entry only, so `env::all` lists one state of the world.
KOVA_RT uint8_t kova_os_env_at(void *world, size_t i, kova_string *name, kova_string *value, const char *at) {
    kova_string n, v;
    if (world == NULL) {
        const uint8_t none = kova_real_env_at(i, &n, &v);
        if (none != 0) return none;
    } else {
        struct kova_world *w = i == 0 ? kova_sim_here(world, at) : kova_sim_mine(world, at);
        const struct kova_sim_proc *p = kova_sim_proc_now(w);
        if (i >= p->var_count) return 2;
        n = p->vars[i].name;
        v = p->vars[i].value;
    }
    kova_drop_string(name);
    *name = kova_clone_string(n, at);
    kova_drop_string(value);
    *value = kova_clone_string(v, at);
    return 0;
}

// A path walked on the world's disk up to its last name, as Linux walks one: `dir`, the
// directory the last name is in, and `name`, a view into the path or into a link's target;
// or, where the path ends at a directory it reaches itself, `/` or a last name `.` or `..`,
// `dir` is that directory, `name` empty, and `dots` 1 for `.`, 2 for `..`. `slash` says a `/`
// follows the last name, which must then be a directory. `real` is `dir`'s path, absolute
// and clean, every link resolved, empty for `/`. `hops` counts the links followed.
struct kova_sim_path {
    size_t dir;
    kova_string name;
    uint8_t dots;
    bool slash;
    struct kova_bytes real;
    unsigned hops;
};

// The most links one walk follows, Linux's: past it the walk fails as with `ELOOP`, another
// failure (4).
#define KOVA_SIM_HOPS 40

// Whether node `n` lets its owner do what `bits` asks, of `0400` read, `0200` write and
// `0100` search: the world's one user owns every node.
KOVA_FN bool kova_sim_may(const struct kova_world *w, size_t n, uint32_t bits) {
    return (w->nodes[n].mode & bits) == bits;
}

// Whether a failure to find what a path names means nothing is there, as a question about a
// path reads it: 5 a part missing, or 9 a part before the last no directory (a file followed
// by `/` too), as on the OS.
KOVA_FN bool kova_sim_nothing(uint8_t failure) {
    return failure == 5 || failure == 9;
}

// Puts `p`'s last name on `p->real`, which then names what `p` names, empty for `/`.
KOVA_FN void kova_sim_enter(struct kova_sim_path *p) {
    if (p->name.len == 0) return;
    kova_putc(&p->real, '/');
    kova_put(&p->real, p->name.ptr, p->name.len);
}

enum kova_sim_lookup_mode {
    KOVA_SIM_NO_FOLLOW = 0,
    KOVA_SIM_FOLLOW = 1,
    KOVA_SIM_CREATE_FILE = 2,
    KOVA_SIM_CREATE_FOLLOW = KOVA_SIM_CREATE_FILE | KOVA_SIM_FOLLOW,
};

static uint8_t kova_sim_lookup(struct kova_world *w, struct kova_sim_path *p, enum kova_sim_lookup_mode mode, size_t *node, size_t *k, const char *at);

static uint8_t kova_sim_walk_on(struct kova_world *w, kova_string path, uint32_t make, struct kova_sim_path *p, const char *at);

// Follows the link `link`, whose entry is in `p->dir`, to what it leads to, through each
// link after it, into `*node` and `*k`, as `kova_sim_lookup` gives them, and `*q`, the walk
// of its target, from `p->dir` where the target is relative, whose `real` the caller frees:
// 0, or the failure.
static uint8_t kova_sim_follow(struct kova_world *w, size_t link, const struct kova_sim_path *p, struct kova_sim_path *q, enum kova_sim_lookup_mode mode, size_t *node, size_t *k, const char *at) {
    *q = (struct kova_sim_path){.dir = p->dir, .hops = p->hops + 1};
    if (q->hops > KOVA_SIM_HOPS) return 4;
    kova_put(&q->real, p->real.f_items, p->real.f_count);
    const struct kova_bytes *t = &w->nodes[link].target;
    const uint8_t failure = kova_sim_walk_on(w, (kova_string){t->f_items, t->f_count, 0}, false, q, at);
    // A fixture link's target must be a fixture too. Check its parent before looking up
    // the final name; clearing that name also prevents a create-on-miss outside the tree.
    if (w->nodes[link].fixture && !w->nodes[q->dir].fixture) {
        q->name = (kova_string){0};
        return 5;
    }
    return failure != 0 ? failure : kova_sim_lookup(w, q, mode, node, k, at);
}

// Walks `path` on from `p->dir`, or from `/` where it is absolute, to its last name, into
// `*p`: 0, or the failure, as `std::os` numbers them: 5 a part missing, or an empty path; 9
// a part that is no directory; 6 a directory that can't be searched; 4 a NUL in the path, or
// a link too many. A link before the last name is followed. With `make`, `KOVA_SIM_MAKE` and
// permission bits, as `fs::mkdir`, a missing part is made a directory with those bits less
// the umask, the last too, and a part that is something else, a link to nothing too, is 7.
static uint8_t kova_sim_walk_on(struct kova_world *w, kova_string path, uint32_t make, struct kova_sim_path *p, const char *at) {
    if (path.len > 0 && memchr(path.ptr, 0, path.len) != NULL) return 4;
    if (path.len == 0) return 5;
    if (path.ptr[0] == '/') {
        p->dir = 0;
        p->real.f_count = 0;
    }
    for (size_t i = 0;;) {
        while (i < path.len && path.ptr[i] == '/') i++;
        if (i == path.len) return 0;
        size_t end = i;
        while (end < path.len && path.ptr[end] != '/') end++;
        const kova_string part = {path.ptr + i, end - i, 0};
        i = end;
        while (i < path.len && path.ptr[i] == '/') i++;
        const bool last = i == path.len;
        const uint8_t dots = kova_eq_string(part, KOVA_STRING(".", 1)) ? 1 : kova_eq_string(part, KOVA_STRING("..", 2)) ? 2 : 0;
        p->slash = end < path.len;
        if (last && dots == 0 && !make) {
            p->name = part;
            return 0;
        }
        if (!kova_sim_may(w, p->dir, 0100)) return 6;
        p->dots = dots;
        if (dots == 2) {
            p->dir = w->nodes[p->dir].parent;
            while (p->real.f_count > 0 && ((uint8_t *)p->real.f_items)[p->real.f_count - 1] != '/') p->real.f_count--;
            if (p->real.f_count > 0) p->real.f_count--;
        } else if (dots == 0) {
            size_t k;
            size_t child;
            if (kova_sim_find(&w->nodes[p->dir], part, &k)) {
                child = w->nodes[p->dir].entries[k].node;
                if (w->nodes[child].kind == 3) {
                    // The directory the link leads to, whose path is `real` from here.
                    struct kova_sim_path q;
                    uint8_t failure = kova_sim_follow(w, child, p, &q, KOVA_SIM_FOLLOW, &child, &k, at);
                    p->hops = q.hops;
                    if (failure == 0 && w->nodes[child].kind != 2) failure = 9;
                    if (failure != 0) {
                        kova_bytes_free(q.real);
                        return make && kova_sim_nothing(failure) ? 7 : failure;
                    }
                    kova_sim_enter(&q);
                    kova_bytes_free(p->real);
                    p->real = q.real;
                    p->dir = child;
                    if (last) return 0;
                    continue;
                }
                if (w->nodes[child].kind != 2) return make ? 7 : 9;
            } else {
                if (!make) return 5;
                // A directory removed, as the working directory may be, takes no new name.
                if (w->nodes[p->dir].names == 0) return 5;
                if (!kova_sim_may(w, p->dir, 0200)) return 6;
                child = kova_sim_node_new(w, 2, make & 0777 & ~KOVA_SIM_UMASK, p->dir, at);
                kova_sim_link(w, p->dir, part, child, at);
            }
            p->dir = child;
            kova_putc(&p->real, '/');
            kova_put(&p->real, part.ptr, part.len);
        }
        if (last) return 0;
    }
}

// Walks `path`, from `/` where it is absolute, else from the working directory of the process
// whose task runs, as `kova_sim_walk_on`, into `*p`, whose `real` the caller frees.
KOVA_FN uint8_t kova_sim_walk(struct kova_world *w, kova_string path, uint32_t make, struct kova_sim_path *p, const char *at) {
    const struct kova_sim_proc *proc = kova_sim_proc_now(w);
    *p = (struct kova_sim_path){.dir = proc->cwd};
    if (proc->cwd != 0) kova_put(&p->real, proc->cwd_path.ptr, proc->cwd_path.len);
    return kova_sim_walk_on(w, path, make, p, at);
}

// The node the walked path `p` names, into `*node`, and the place of its entry in `p->dir`
// into `*k`, where it has one: 0, or the failure: 5 nothing there, 9 what is no directory
// followed by `/`, a link too, 6 a directory that can't be searched. A followed link replaces
// `*p` with the walk of its target, even when the target isn't there. An `O_CREAT` lookup
// refuses a trailing slash with `IsDir` before looking up the last name, as Linux does.
static uint8_t kova_sim_lookup(struct kova_world *w, struct kova_sim_path *p, enum kova_sim_lookup_mode mode, size_t *node, size_t *k, const char *at) {
    *node = p->dir;
    *k = 0;
    if (p->name.len == 0) return 0;
    if (!kova_sim_may(w, p->dir, 0100)) return 6;
    if (p->slash && (mode & KOVA_SIM_CREATE_FILE)) return 8;
    if (!kova_sim_find(&w->nodes[p->dir], p->name, k)) return 5;
    *node = w->nodes[p->dir].entries[*k].node;
    const bool slash = p->slash;
    if ((mode & KOVA_SIM_FOLLOW) && w->nodes[*node].kind == 3) {
        struct kova_sim_path q;
        const uint8_t failure = kova_sim_follow(w, *node, p, &q, mode, node, k, at);
        kova_bytes_free(p->real);
        *p = q;
        p->slash = slash || q.slash;
        if (failure != 0) return failure;
    }
    return slash && w->nodes[*node].kind != 2 ? 9 : 0;
}

// The node `path` names, into `*node`, as `kova_sim_walk` and `kova_sim_lookup` find it,
// through a link at its last name with `follow`, and `path` walked into `*p`, whose `real`
// the caller frees: 0, or the failure.
KOVA_FN uint8_t kova_sim_resolve(struct kova_world *w, kova_string path, bool follow, struct kova_sim_path *p, size_t *node, size_t *k, const char *at) {
    const uint8_t failure = kova_sim_walk(w, path, false, p, at);
    return failure != 0 ? failure : kova_sim_lookup(w, p, follow ? KOVA_SIM_FOLLOW : KOVA_SIM_NO_FOLLOW, node, k, at);
}

// The path `p` names, absolute and clean, an owned string; `p->real` is let go.
KOVA_FN kova_string kova_sim_real(struct kova_sim_path *p) {
    kova_sim_enter(p);
    if (p->real.f_count == 0) kova_putc(&p->real, '/');
    return kova_bytes_string(p->real);
}

// A new description of `kind`, of node `node` for a file, named `name`, which it takes, with
// one reference: its place in `opens`.
KOVA_FN size_t kova_sim_open_new(struct kova_world *w, uint8_t kind, size_t node, bool append, kova_string name, const char *at) {
    if (kind == KOVA_SIM_FILE) w->nodes[node].opens++;
    w->opens = kova_resize(w->opens, w->open_count + 1, sizeof *w->opens, at);
    w->opens[w->open_count] = (struct kova_sim_open){.kind = kind, .node = node, .refs = 1, .append = append, .name = name};
    return w->open_count++;
}

// As `os::sim_open`, in the turn of the task that runs, and whether it made the file into
// `*made`: the open that makes a file opens it whatever its mode, as on the OS.
KOVA_FN int32_t kova_sim_open(struct kova_world *w, kova_string path, uint8_t how, uint32_t bits, bool *made, const char *at) {
    *made = false;
    struct kova_sim_path p;
    size_t node, k;
    const bool create = how != 0 && how != KOVA_OPEN_RANDOM_FAIL;
    const enum kova_sim_lookup_mode mode = !create ? KOVA_SIM_FOLLOW
                                         : how == 3 ? KOVA_SIM_CREATE_FILE : KOVA_SIM_CREATE_FOLLOW;
    uint8_t failure = kova_sim_walk(w, path, false, &p, at);
    if (failure == 0) failure = kova_sim_lookup(w, &p, mode, &node, &k, at);
    if (failure == 0) {
        if (how == 3) failure = 7;
        else if (w->nodes[node].kind == 2) failure = 8;
        else if (!kova_sim_may(w, node, how == 0 ? 0400 : how >= KOVA_OPEN_RANDOM_FAIL ? 0600 : 0200)) failure = 6;
        else if (how == 1) {
            // A truncation changes the file, empty already too, as Linux's `O_TRUNC`.
            kova_sim_file_set_size(&w->nodes[node].file, 0);
            kova_sim_file_changed(w, node);
        }
    } else if (failure == 5 && create && p.name.len > 0) {
        if (w->nodes[p.dir].names == 0) failure = 5;
        else if (!kova_sim_may(w, p.dir, 0200)) failure = 6;
        else {
            failure = 0;
            node = kova_sim_node_new(w, 1, bits & 0777 & ~KOVA_SIM_UMASK, 0, at);
            kova_sim_link(w, p.dir, p.name, node, at);
            *made = true;
        }
    }
    if (failure == 0 && w->open_count >= INT32_MAX - 3) failure = 4;
    if (failure != 0) {
        kova_bytes_free(p.real);
        return -(int32_t)failure;
    }
    return (int32_t)(3 + kova_sim_open_new(w, KOVA_SIM_FILE, node, how == 2, kova_sim_real(&p), at));
}

// `os::sim_open(world, path, how, bits)`: as `os::open`, on the world's disk: its number, or
// the failure, negative. A file to write that is missing is made, `bits` less the world's
// umask, in a directory that is there, where a link to nothing leads too, but to be new
// (`how` 3), where nothing may be at the path, a link neither. A slash after the last name
// is 8 for any creating open, as on Linux.
KOVA_RT int32_t kova_native_os_sim_open(void *world, const kova_string *path, uint8_t how, uint32_t bits, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return -KOVA_CANCELLED;
    bool made;
    return kova_sim_open(w, *path, how, bits, &made, at);
}

// `os::sim_cwd(world)`: the working directory of the process whose task runs, the world's
// own `KOVA_SIM_CWD`, into `*out`, the result's home, which holds nothing yet.
KOVA_RT void kova_core_sim_cwd(kova_string *out, void *world, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    *out = kova_clone_string(kova_sim_proc_now(w)->cwd_path, at);
}

// `os::sim_realpath(world, path, mut text)`: as `os::realpath`, on the world's disk: the path
// walked, every link followed, absolute and clean, into `*out`, and 0, or the failure: 5
// where nothing is there.
KOVA_RT uint8_t kova_native_os_sim_realpath(void *world, const kova_string *path, kova_string *out, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
    if (failure != 0) {
        kova_bytes_free(p.real);
        return kova_sim_nothing(failure) ? 5 : failure;
    }
    kova_drop_string(out);
    *out = kova_sim_real(&p);
    return 0;
}

KOVA_FN void kova_sim_stat_fields(const struct kova_sim_node *n, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    *kind = n->kind;
    *size = n->kind == 3 ? n->target.f_count : n->file.size;
    *mode = n->mode & 0777;
    *seconds = n->mtime_seconds;
    *nanos = n->mtime_nanos;
}

// `os::sim_stat(world, path, follow, mut kind, mut size, mut mode, mut seconds, mut nanos)`: as
// `os::stat`, on the world's disk: through a link at the last name with `follow` or a slash
// after it. A directory's size is 0, a link's its target's length.
KOVA_RT uint8_t kova_native_os_sim_stat(void *world, const kova_string *path, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    struct kova_sim_path p;
    size_t node, k;
    const bool slash = path->len > 0 && path->ptr[path->len - 1] == '/';
    const uint8_t failure = kova_sim_resolve(w, *path, follow || slash, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return kova_sim_nothing(failure) ? 5 : failure;
    kova_sim_stat_fields(&w->nodes[node], kind, size, mode, seconds, nanos);
    return 0;
}

// `os::sim_readdir(world, path, mut text)`: as `os::readdir`, on the world's disk, whose
// directories keep their entries in order.
KOVA_RT uint8_t kova_native_os_sim_readdir(void *world, const kova_string *path, kova_string *out, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return kova_sim_nothing(failure) ? 5 : failure;
    const struct kova_sim_node *d = &w->nodes[node];
    if (d->kind != 2) return 9;
    if (!kova_sim_may(w, node, 0400)) return 6;
    struct kova_bytes packed = {0};
    for (size_t i = 0; i < d->entry_count; i++) {
        kova_putc(&packed, (char)w->nodes[d->entries[i].node].kind);
        kova_put(&packed, d->entries[i].name.ptr, d->entries[i].name.len);
        kova_putc(&packed, 0);
    }
    kova_drop_string(out);
    *out = kova_bytes_string(packed);
    return 0;
}

// `os::sim_mkdir(world, path, mode)`: as `os::mkdir`, on the world's disk: each missing
// directory made, `mode` less the world's umask.
KOVA_RT uint8_t kova_native_os_sim_mkdir(void *world, const kova_string *path, uint32_t mode, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path p;
    const uint8_t failure = kova_sim_walk(w, *path, KOVA_SIM_MAKE | (mode & 0777), &p, at);
    kova_bytes_free(p.real);
    return failure;
}

// The failure of taking the name of what `p` names, the node `node` at place `k`, out of its
// directory, as `rmdir` and `rename` fail on one: 0, or 4 for `/`, `.` and the working
// directory's, or 16 for `..`, which holds what was walked through; 6 where the directory
// can't be written.
KOVA_FN uint8_t kova_sim_unnamed(const struct kova_world *w, const struct kova_sim_path *p) {
    if (p->name.len == 0) return p->dots == 2 ? 16 : 4;
    return kova_sim_may(w, p->dir, 0300) ? 0 : 6;
}

// `os::sim_remove(world, path)`: as `os::remove`, on the world's disk.
KOVA_RT uint8_t kova_native_os_sim_remove(void *world, const kova_string *path, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path p;
    size_t node, k;
    uint8_t failure = kova_sim_resolve(w, *path, false, &p, &node, &k, at);
    kova_bytes_free(p.real);
    // A link to a directory followed by `/` names the directory, which isn't removed (9).
    if (failure == 9) {
        failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
        kova_bytes_free(p.real);
        return failure == 0 ? 9 : kova_sim_nothing(failure) ? 0 : failure;
    }
    if (failure != 0) return kova_sim_nothing(failure) ? 0 : failure;
    failure = kova_sim_unnamed(w, &p);
    if (failure != 0) return failure;
    if (w->nodes[node].fixture) return 6;
    if (w->nodes[node].entry_count > 0) return 16;
    kova_sim_unlink(w, p.dir, k);
    return 0;
}

// Takes the entry at place `k` out of the directory `dir`, and where it is a directory,
// everything under it first, as `os::remove_tree` on the real disk: 0, or the first failure,
// 6 where a directory can't be read and searched, or written, with every other entry
// removed still. A directory that can't be read is still removed where it is empty.
KOVA_FN uint8_t kova_sim_remove_at(struct kova_world *w, size_t dir, size_t k) {
    const size_t node = w->nodes[dir].entries[k].node;
    if (w->nodes[node].fixture) return 6;
    uint8_t failure = 0;
    if (w->nodes[node].kind == 2 && !kova_sim_may(w, node, 0500)) {
        failure = 6;
    } else if (w->nodes[node].kind == 2) {
        // From the last, so a removal moves no entry not yet reached.
        for (size_t i = w->nodes[node].entry_count; i-- > 0;) {
            const uint8_t under = kova_sim_remove_at(w, node, i);
            if (failure == 0) failure = under;
        }
    }
    if (!kova_sim_may(w, dir, 0300)) return failure != 0 ? failure : 6;
    if (w->nodes[node].entry_count > 0) return failure != 0 ? failure : 16;
    kova_sim_unlink(w, dir, k);
    return 0;
}

// `os::sim_remove_tree(world, path)`: as `os::remove_tree`, on the world's disk, never through
// a link at its last name or under it. Its last name is read without the `/`s after it, as
// the real disk's, so a file or a link followed by `/` is the file or the link.
KOVA_RT uint8_t kova_native_os_sim_remove_tree(void *world, const kova_string *named, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path p;
    size_t node, k;
    kova_string path = *named;
    while (path.len > 1 && path.ptr[path.len - 1] == '/') path.len--;
    uint8_t failure = kova_sim_resolve(w, path, false, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return kova_sim_nothing(failure) ? 0 : failure;
    // `/`, `.` and `..`, whose tree stays.
    if (p.name.len == 0) return kova_sim_unnamed(w, &p);
    return kova_sim_remove_at(w, p.dir, k);
}

// `os::sim_rename(world, from, to)`: as `os::rename`, on the world's disk, as Linux's
// `rename`: a file replaces a file at `to`, a directory an empty directory; a directory
// can't go under itself (4); a name onto itself does nothing.
KOVA_RT uint8_t kova_native_os_sim_rename(void *world, const kova_string *from, const kova_string *to, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path a, b;
    size_t node, k, there, place;
    uint8_t failure = kova_sim_resolve(w, *from, false, &a, &node, &k, at);
    kova_bytes_free(a.real);
    if (failure != 0) return failure;
    failure = kova_sim_walk(w, *to, false, &b, at);
    kova_bytes_free(b.real);
    if (failure != 0) return failure;
    failure = kova_sim_unnamed(w, &a);
    if (failure == 0) failure = kova_sim_unnamed(w, &b);
    if (failure != 0) return failure == 16 ? 4 : failure;
    const bool dir = w->nodes[node].kind == 2;
    const uint8_t found = kova_sim_lookup(w, &b, KOVA_SIM_NO_FOLLOW, &there, &place, at);
    if (found == 0 && there == node) return 0;
    if (found != 0 && found != 5) return found;
    if (w->nodes[node].fixture || (found == 0 && w->nodes[there].fixture)) return 6;
    if (!dir && b.slash) return 9;
    if (found == 0) {
        const struct kova_sim_node *t = &w->nodes[there];
        if (dir && t->kind != 2) return 9;
        if (!dir && t->kind == 2) return 8;
        if (t->entry_count > 0) return 16;
    } else if (w->nodes[b.dir].names == 0) return 5;
    if (dir) {
        for (size_t d = b.dir;; d = w->nodes[d].parent) {
            if (d == node) return 4;
            if (d == 0) break;
        }
    }
    // The name at `to` goes first, then the one at `from`, whose place may have moved.
    if (found == 0) kova_sim_unlink(w, b.dir, place);
    w->nodes[node].names++;
    kova_sim_find(&w->nodes[a.dir], a.name, &k);
    kova_sim_unlink(w, a.dir, k);
    kova_sim_link(w, b.dir, b.name, node, at);
    w->nodes[node].names--;
    return 0;
}

// `os::sim_symlink(world, target, path)`: as `os::symlink`, on the world's disk: a link,
// `0o777` as on Linux, holding a copy of `target`. A link already at `path` to `target` is
// success; anything else there is 7, followed by `/` too; as Linux gives them, an empty
// target is 5, and so is a new name followed by `/`.
KOVA_RT uint8_t kova_native_os_sim_symlink(void *world, const kova_string *target, const kova_string *path, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    if (target->len > 0 && memchr(target->ptr, 0, target->len) != NULL) return 4;
    struct kova_sim_path p;
    size_t node, k;
    uint8_t failure = kova_sim_walk(w, *path, false, &p, at);
    kova_bytes_free(p.real);
    if (failure != 0) return failure;
    const bool slash = p.slash;
    p.slash = false;
    failure = kova_sim_lookup(w, &p, KOVA_SIM_NO_FOLLOW, &node, &k, at);
    if (failure == 0) {
        const struct kova_sim_node *n = &w->nodes[node];
        const bool same = !slash && n->kind == 3 && kova_eq_string((kova_string){n->target.f_items, n->target.f_count, 0}, *target);
        return same ? 0 : 7;
    }
    if (failure != 5 || slash || target->len == 0) return failure;
    if (w->nodes[p.dir].names == 0) return 5;
    if (!kova_sim_may(w, p.dir, 0200)) return 6;
    node = kova_sim_node_new(w, 3, 0777, 0, at);
    kova_put(&w->nodes[node].target, target->ptr, target->len);
    kova_sim_link(w, p.dir, p.name, node, at);
    return 0;
}

// `os::sim_readlink(world, path, mut text)`: as `os::readlink`, on the world's disk: the
// link's target into `*out`, and 0, or the failure: 5 where no link is there.
KOVA_RT uint8_t kova_native_os_sim_readlink(void *world, const kova_string *path, kova_string *out, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, false, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return kova_sim_nothing(failure) ? 5 : failure;
    const struct kova_sim_node *n = &w->nodes[node];
    if (n->kind != 3) return 5;
    kova_drop_string(out);
    *out = kova_clone_string((kova_string){n->target.f_items, n->target.f_count, 0}, at);
    return 0;
}

// `os::sim_same_file(world, a, b, mut same)`: as `os::same_file`, on the world's disk:
// whether `a` and `b` lead to one node.
KOVA_RT uint8_t kova_native_os_sim_same_file(void *world, const kova_string *a, const kova_string *b, bool *same, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    const kova_string paths[2] = {*a, *b};
    size_t nodes[2];
    *same = false;
    for (int i = 0; i < 2; i++) {
        struct kova_sim_path p;
        size_t k;
        const uint8_t failure = kova_sim_resolve(w, paths[i], true, &p, &nodes[i], &k, at);
        kova_bytes_free(p.real);
        if (failure != 0) return kova_sim_nothing(failure) ? 0 : failure;
    }
    *same = nodes[0] == nodes[1];
    return 0;
}

// `os::sim_chmod(world, path, mode)`: as `os::chmod`, on the world's disk, through links:
// the world's one user owns every node, so only the walk is checked.
KOVA_RT uint8_t kova_native_os_sim_chmod(void *world, const kova_string *path, uint32_t mode, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return failure;
    if (w->nodes[node].fixture) return 6;
    w->nodes[node].mode = mode;
    return 0;
}

// `os::sim_set_mtime(world, path, seconds, nanos)`: as `os::set_mtime`, on the world's disk,
// through links, to the nanosecond: the time stays until the next change sets the calendar
// clock's (`kova_sim_touch`). The world's one user owns every node, so only the walk is
// checked.
KOVA_RT uint8_t kova_native_os_sim_set_mtime(void *world, const kova_string *path, int64_t seconds, uint32_t nanos, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return failure;
    if (w->nodes[node].fixture) return 6;
    w->nodes[node].mtime_seconds = seconds;
    w->nodes[node].mtime_nanos = nanos;
    return 0;
}

// `os::sim_sync_dir(world, path)`: as `os::sync_dir`, on the world's disk, where a change is
// whole once made, so only the path is checked, through links, as the OS opens it: 9 where
// a file is, and 6 where the directory can't be read.
KOVA_RT uint8_t kova_native_os_sim_sync_dir(void *world, const kova_string *path, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    struct kova_sim_path p;
    size_t node, k;
    const uint8_t failure = kova_sim_resolve(w, *path, true, &p, &node, &k, at);
    kova_bytes_free(p.real);
    if (failure != 0) return failure;
    if (w->nodes[node].kind != 2) return 9;
    return kova_sim_may(w, node, 0400) ? 0 : 6;
}

// `os::sim_mkdtemp(world, mut text)`: as `os::mkdtemp`, on the world's disk: a new directory,
// `0o700`, `/tmp/tmp.` and six letters and digits from the world's seeded generator, a name
// not taken, that path into `*out`, through a link at `/tmp` too, as the real disk's, and 0,
// or the failure, as where `/tmp` was removed.
KOVA_RT uint8_t kova_os_sim_mkdtemp(void *world, kova_string *out, const char *at) {
    static const char letters[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    char name[] = "/tmp/tmp.XXXXXX";
    for (;;) {
        uint64_t bits = kova_sim_next(&w->temp_rng);
        for (size_t i = sizeof name - 7; i < sizeof name - 1; i++, bits /= 62) name[i] = letters[bits % 62];
        struct kova_sim_path p;
        size_t node, k;
        const uint8_t failure = kova_sim_resolve(w, KOVA_STRING(name, sizeof name - 1), false, &p, &node, &k, at);
        if (failure == 0) {
            kova_bytes_free(p.real);
            continue;
        }
        uint8_t made = failure;
        if (failure == 5 && p.name.len > 0) {
            made = w->nodes[p.dir].names == 0 ? 5 : !kova_sim_may(w, p.dir, 0300) ? 6 : 0;
        }
        if (made != 0) {
            kova_bytes_free(p.real);
            return made;
        }
        kova_sim_link(w, p.dir, p.name, kova_sim_node_new(w, 2, 0700, p.dir, at), at);
        kova_bytes_free(p.real);
        kova_drop_string(out);
        *out = kova_clone_string(KOVA_STRING(name, sizeof name - 1), at);
        return 0;
    }
}

// The description that file number `fd` of process `p` refers to (see `kova_sim_proc`).
KOVA_FN int32_t kova_sim_desc(const struct kova_sim_proc *p, int32_t fd) {
    return fd < 3 ? p->std[fd] : fd - 3;
}

// A regular file behind a descriptor (including a redirected standard stream).
KOVA_FN struct kova_sim_node *kova_sim_fd_node(struct kova_world *w, int32_t d) {
    if (d < 0 || w->opens[d].kind != KOVA_SIM_FILE) return NULL;
    return &w->nodes[w->opens[d].node];
}

KOVA_FN uint8_t kova_sim_read_exact_at(struct kova_world *w, int32_t d, uint64_t offset, uint8_t *items, size_t count) {
    const struct kova_sim_node *n = kova_sim_fd_node(w, d);
    if (n == NULL) return d == KOVA_SIM_NULL ? KOVA_UNEXPECTED_EOF : 4;
    return kova_sim_file_get(&n->file, offset, items, count) < count ? KOVA_UNEXPECTED_EOF : 0;
}

KOVA_FN void kova_sim_write_file(struct kova_world *w, size_t node, uint64_t offset, const uint8_t *items, size_t count) {
    if (count == 0) return;
    kova_sim_file_put(&w->nodes[node].file, offset, items, count, "a file on the simulated disk");
    kova_sim_file_changed(w, node);
}

KOVA_FN uint8_t kova_sim_write_at(struct kova_world *w, int32_t d, uint64_t offset, const uint8_t *items, size_t count) {
    if (kova_sim_fd_node(w, d) == NULL) return 4;
    kova_sim_write_file(w, w->opens[d].node, offset, items, count);
    return 0;
}

KOVA_FN uint8_t kova_sim_set_size(struct kova_world *w, int32_t d, uint64_t size) {
    struct kova_sim_node *n = kova_sim_fd_node(w, d);
    if (n == NULL) return 4;
    kova_sim_file_set_size(&n->file, size);
    kova_sim_file_changed(w, w->opens[d].node);
    return 0;
}

KOVA_FN void kova_sim_file_stat(struct kova_world *w, int32_t d, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) {
    const struct kova_sim_node *n = kova_sim_fd_node(w, d);
    if (n != NULL) {
        kova_sim_stat_fields(n, kind, size, mode, seconds, nanos);
    } else {
        // The simulated streams outside the disk have no inode metadata.
        *kind = 4;
        *size = 0;
        *mode = 0;
        *seconds = 0;
        *nanos = 0;
    }
}

// `os::sim_read_all(world, stop, fd, limit, mut text)`: the rest of the file into `*out`, an owned
// string, from where the file's position is, which moves to its end; a pipe's until its
// write end is closed everywhere, waited for through `stop`. Gives 0, or the reason the stop
// stopped with, what was read dropped.
KOVA_RT uint8_t kova_os_sim_read_all(void *world, void *stop, int32_t fd, size_t limit, kova_string *out, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    const int32_t d = kova_sim_desc(kova_sim_proc_now(w), fd);
    struct kova_bytes got = {0};
    for (;;) {
        kova_bytes_reserve(&got, 4096);
        const size_t room = kova_bytes_tail_room(&got);
        const size_t left = limit - got.f_count;
        const int64_t n = kova_sim_desc_get(w, stop, d, (uint8_t *)got.f_items + got.f_count, room <= left ? room : left + 1, at);
        if (n < 0) {
            kova_bytes_free(got);
            return (uint8_t)-n;
        }
        if (n == 0) break;
        if ((size_t)n > left) {
            kova_bytes_free(got);
            return KOVA_READ_TOO_LARGE;
        }
        got.f_count += (size_t)n;
    }
    kova_drop_string(out);
    *out = kova_bytes_string(got);
    return 0;
}

// The bytes written to file `o` at its position, or at its end when it was opened to append,
// and the position moved past them; `KOVA_NO_SPACE`, nothing written, past the largest size a file
// can have, `i64.MAX`, as `write_at` gives.
KOVA_FN uint8_t kova_sim_file_write(struct kova_world *w, struct kova_sim_open *o, const uint8_t *items, size_t count) {
    if (count == 0) return 0;
    // A resize through another description doesn't move this one's position.
    if (o->append) o->pos = w->nodes[o->node].file.size;
    if ((uint64_t)o->pos > INT64_MAX || count > INT64_MAX - o->pos) return KOVA_NO_SPACE;
    kova_sim_write_file(w, o->node, o->pos, items, count);
    o->pos += count;
    return 0;
}

// `os::close(world, fd)`: the file closed on the real OS, when `world` is NULL, else on the
// simulated world. A failure is ignored, as a drop can't report one. A standard
// stream stays open, as `fs::FileWriter.stdout(io)` dropped leaves it to `stdout::print`. A
// simulated file's node whose names were all removed is freed with its last open.
KOVA_RT void kova_os_close(void *world, int32_t fd, const char *at) {
    if (world == NULL) {
        if (fd >= 3) kova_real_close(fd);
        return;
    }
    struct kova_world *w = kova_sim_here(world, at);
    if (fd < 3) return;
    kova_sim_desc_drop(w, fd - 3);
}

// Panics unless `what`, a file or a socket, of the world `file` is used through an `io` of
// the same world, `io`; NULL is the real OS's world.
KOVA_FN void kova_same_world(const void *file, const void *io, const char *what, const char *at) {
    if (file != io) {
        const char *opened = file == NULL ? "the real OS" : "a testing::World";
        const char *used = io == NULL ? "the real OS's std::Io" : file == NULL ? "a testing::World" : "another testing::World";
        char reason[360];
        snprintf(reason, sizeof reason, "a %s %s opened is used through %s, another world, where it means nothing: use a %s through the `io` that opened it", what, opened, used, what);
        kova_panic(reason, at);
    }
}

// `os::same_world(file, io)`, for a file.
KOVA_RT void kova_os_same_world(void *file, void *io, const char *at) {
    kova_same_world(file, io, "file", at);
}


// `fs::Draft` on the world's disk: a draft is a file node with no name, open, and the
// directory it goes in, open too, so the world's drop panics while either is; `finish`
// gives it the name in one step, as Linux's `rename` replaces a file.

// `os::sim_draft_open`: as `os::draft_open`, on the world's disk: a new node with no name,
// `0o600` if private (with no follow of the last link), `mode` less the world's umask
// otherwise. Gives its number
// or a negative failure, the directory's number in `*dir`, and its name there in `*name`.
KOVA_RT int32_t kova_native_os_sim_draft_open(void *world, const kova_string *path, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return -KOVA_CANCELLED;
    struct kova_sim_path p;
    size_t node, k;
    uint8_t failure = kova_sim_walk(w, *path, false, &p, at);
    // On Linux a private draft opens its parent for reading, to sync it at finish.
    // A trailing slash (or a final dot) only asks what directory the path names.
    if (failure == 0 && private_file && !p.slash && p.name.len > 0 && !kova_sim_may(w, p.dir, 0400)) failure = 6;
    if (failure == 0) failure = kova_sim_lookup(w, &p, !private_file || p.slash ? KOVA_SIM_FOLLOW : KOVA_SIM_NO_FOLLOW, &node, &k, at);
    if (failure == 0) failure = p.name.len == 0 || w->nodes[node].kind == 2 ? 8 : 0;
    else if (failure == 5 && p.name.len > 0 && !p.slash) failure = w->nodes[p.dir].names == 0 ? 5 : 0;
    if (failure == 0 && !kova_sim_may(w, p.dir, 0300)) failure = 6;
    if (failure == 0 && w->open_count >= INT32_MAX - 4) failure = 4;
    if (failure != 0) {
        kova_bytes_free(p.real);
        return -(int32_t)failure;
    }
    kova_drop_string(name);
    *name = kova_clone_string(p.name, at);
    kova_string in = kova_clone_string((kova_string){p.real.f_items, p.real.f_count, 0}, at);
    if (in.len == 0) {
        kova_drop_string(&in);
        in = kova_clone_string(KOVA_STRING("/", 1), at);
    }
    const size_t draft = kova_sim_node_new(w, 1, private_file ? 0600 : mode & 0777 & ~KOVA_SIM_UMASK, 0, at);
    const size_t file = kova_sim_open_new(w, KOVA_SIM_FILE, draft, false, kova_sim_real(&p), at);
    *dir = (int32_t)(3 + kova_sim_open_new(w, KOVA_SIM_FILE, p.dir, false, in, at));
    return (int32_t)(3 + file);
}

// `os::sim_draft_finish`: as `os::draft_finish`, in one step. The node takes `name` in
// `dir`, keeping its modification time and (if private) mode. Gives 0 or the failure:
// 5 where the directory was removed, 6 where it can't be written, 8 where a directory took the name.
KOVA_RT uint8_t kova_native_os_sim_draft_finish(void *world, int32_t fd, int32_t dir, const kova_string *name, bool private_file, const char *at) {
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return KOVA_CANCELLED;
    const size_t draft = w->opens[fd - 3].node;
    const size_t d = w->opens[dir - 3].node;
    if (w->nodes[d].names == 0) return 5;
    if (!kova_sim_may(w, d, 0300)) return 6;
    size_t k;
    if (kova_sim_find(&w->nodes[d], *name, &k)) {
        const size_t there = w->nodes[d].entries[k].node;
        if (w->nodes[there].kind == 2) return 8;
        if (!private_file && w->nodes[there].kind == 1) w->nodes[draft].mode = w->nodes[there].mode;
        kova_sim_unlink(w, d, k);
    }
    kova_sim_link(w, d, *name, draft, at);
    return 0;
}

// `os::draft_drop(world, fd, dir, temp)`: the draft closed, on the real OS when `world` is
// NULL, else on the simulated world, as `os::close` closes a file: a hidden file, `temp`,
// not yet renamed, is removed first, and the directory closed after. A failure is ignored.
KOVA_RT void kova_native_os_draft_drop(void *world, int32_t fd, int32_t dir, const kova_string *temp, const char *at) {
    kova_os_close(world, fd, at);
    if (world == NULL && temp->len > 0) kova_real_unlink(dir, *temp, at);
    kova_os_close(world, dir, at);
}

// `fs::Walk` on either disk. A level snapshots names only, and the next call opens a
// yielded directory from its parent, not from the path returned to the caller.
struct kova_walk {
    struct kova_world *world;
    struct kova_walk_dir *top;
    bool descend;
};

struct kova_stop;
static int kova_stop_reason(const struct kova_stop *s); // stop.h

KOVA_FN uint8_t kova_walk_sim_dir(struct kova_world *w, struct kova_walk_dir *level, kova_string name, const char *at) {
    size_t node, k;
    if (level->parent == NULL) {
        struct kova_sim_path p;
        const uint8_t failure = kova_sim_resolve(w, name, true, &p, &node, &k, at);
        kova_bytes_free(p.real);
        if (failure != 0) return failure;
    } else {
        const size_t dir = level->parent->node;
        if (!kova_sim_may(w, dir, 0100)) return 6;
        if (!kova_sim_find(&w->nodes[dir], name, &k)) return 5;
        node = w->nodes[dir].entries[k].node;
    }
    const struct kova_sim_node *d = &w->nodes[node];
    if (d->kind != 2) return 9; // no links below the root, even after a swap
    if (!kova_sim_may(w, node, 0400)) return 6;
    level->node = node;
    level->count = d->entry_count;
    if (level->count != 0) level->names = kova_resize(NULL, level->count, sizeof *level->names, at);
    for (size_t i = 0; i < level->count; i++) {
        const struct kova_sim_entry ent = d->entries[i];
        level->names[i] = (struct kova_dir_name){kova_clone_string(ent.name, at), w->nodes[ent.node].kind};
    }
    return 0;
}

KOVA_FN kova_string kova_walk_path(kova_string dir, kova_string name) {
    struct kova_bytes path = {0};
    kova_put(&path, dir.ptr, dir.len);
    if (dir.len == 0 || dir.ptr[dir.len - 1] != '/') kova_putc(&path, '/');
    kova_put(&path, name.ptr, name.len);
    return kova_bytes_string(path);
}

KOVA_FN uint8_t kova_walk_push(struct kova_walk *walk, kova_string name, const struct kova_stop *stop, const char *at) {
    struct kova_walk_dir level = {.parent = walk->top};
    uint8_t failure;
    if (walk->world != NULL) {
        failure = kova_walk_sim_dir(walk->world, &level, name, at);
    } else {
        failure = kova_walk_real_dir(&level, name, stop, at);
    }
    if (failure != 0) return failure;
    if (level.parent == NULL) {
        level.path = kova_clone_string(name, at);
    } else {
        level.path = kova_walk_path(level.parent->path, name);
        level.depth = level.parent->depth + 1;
    }
    walk->top = kova_alloc(sizeof level, at);
    *walk->top = level;
    return 0;
}

KOVA_FN void kova_walk_pop(struct kova_walk *walk) {
    struct kova_walk_dir *level = walk->top;
    walk->top = level->parent;
    kova_walk_real_close(level);
    kova_dir_names_free(level->names, level->count);
    kova_drop_string(&level->path);
    free(level);
}

KOVA_RT void kova_os_walk_drop(void *state, const char *at) {
    struct kova_walk *walk = state;
    if (walk == NULL) return;
    if (walk->world != NULL) kova_sim_mine(walk->world, at)->walks--;
    while (walk->top != NULL) kova_walk_pop(walk);
    free(walk);
}

KOVA_RT uint8_t kova_native_os_walk_open(void *world, void *stop, const kova_string *root, void **out, const char *at) {
    uint8_t failure = (uint8_t)kova_stop_reason(stop);
    if (failure != 0) return failure;
    struct kova_walk walk = {.world = world == NULL ? NULL : kova_sim_here(world, at)};
    failure = (uint8_t)kova_stop_reason(stop);
    if (failure != 0) return failure;
    failure = kova_walk_push(&walk, *root, stop, at);
    if (failure != 0) return failure;
    struct kova_walk *state = kova_alloc(sizeof walk, at);
    *state = walk;
    if (walk.world != NULL) walk.world->walks++;
    *out = state;
    return 0;
}

KOVA_RT void kova_os_walk_skip(void **state, const char *at) {
    (void)at;
    struct kova_walk *walk = *state;
    if (walk != NULL) walk->descend = false;
}

// A failed descent leaves the parent positioned at the next sibling.
// Exhaustion or a stop releases all directories and leaves a null state.
KOVA_RT uint8_t kova_os_walk_next(void **state, void *world, void *stop, kova_string *path, uint8_t *kind, size_t *depth, const char *at) {
    struct kova_walk *walk = *state;
    if (walk == NULL) return 0;
    kova_same_world(walk->world, world, "directory walk", at);
    uint8_t failure = (uint8_t)kova_stop_reason(stop);
    if (failure == 0 && world != NULL) kova_sim_here(world, at);
    while (failure == 0 && walk->top != NULL) {
        failure = (uint8_t)kova_stop_reason(stop);
        if (failure != 0) break;
        struct kova_walk_dir *level = walk->top;
        if (walk->descend) {
            walk->descend = false;
            const kova_string name = level->names[level->next - 1].name;
            const uint8_t descent_failure = kova_walk_push(walk, name, stop, at);
            if (descent_failure != 0) {
                // As on successful descent, a stop during the listing ends the walk.
                failure = (uint8_t)kova_stop_reason(stop);
                if (failure != 0) break;
                kova_drop_string(path);
                *path = kova_walk_path(level->path, name);
                return descent_failure;
            }
        } else if (level->next == level->count) {
            kova_walk_pop(walk);
        } else {
            const struct kova_dir_name item = level->names[level->next++];
            kova_drop_string(path);
            *path = kova_walk_path(level->path, item.name);
            *kind = item.kind;
            *depth = level->depth + 1;
            walk->descend = item.kind == 2;
            return 0;
        }
    }
    kova_os_walk_drop(walk, at);
    *state = NULL;
    return failure;
}
