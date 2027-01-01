// What the disk of every OS shares with a simulated world's (`core/sim.h`), and what
// `core/` asks of the real one's names (`os/sys.h`, "Subjects an OS may lack").

// The disk has no room, or a file is as long as one can be (`std::IoError.NoSpace`).
#define KOVA_NO_SPACE 1
// A whole read saw a byte past its limit (`std::IoError.of`).
#define KOVA_READ_TOO_LARGE 18
#define KOVA_UNEXPECTED_EOF 19
#define KOVA_CROSS_DEVICE 20
#define KOVA_SAME_DIRECTORY 21
#define KOVA_ATOMIC_MOVE_UNAVAILABLE 22

// The reasons `std::IoError.Cancelled` and `TimedOut` give, as `std::os`'s `stopped` gives
// them (`IoError.of`).
#define KOVA_CANCELLED 10
#define KOVA_TIMED_OUT 11

// `Io.file_open` modes for read/write opens that keep what is already there.
#define KOVA_OPEN_RANDOM_FAIL 4
#define KOVA_OPEN_RANDOM_CREATE 5

#ifndef KOVA_SYS_WINDOWS_PATHS
#error "the system doesn't say how it reads a path"
#endif

// `os::windows_paths()`.
KOVA_RT bool kova_os_windows_paths(void) {
    return KOVA_SYS_WINDOWS_PATHS;
}

// The most of a small file: its open says so, and the first read then has room for all of it, the NUL and
// the read that finds the end.
#define KOVA_READ_ALL_INITIAL_CAP 4096
// What an open to read found, `read_kind` in `std::os`: a regular file with bytes in it, or anything else.
enum { KOVA_READ_UNCLASSIFIED, KOVA_READ_REGULAR, KOVA_READ_SMALL_REGULAR };
// What an open is for, past `Io.file_open`'s modes, 0 to 5: a lock's file by its path, then an entry of an open directory.
#define KOVA_OPEN_LOCK 6
enum { KOVA_OPEN_DIR = 7, KOVA_OPEN_ENTRY_READER, KOVA_OPEN_ENTRY_WRITER, KOVA_OPEN_ENTRY_LOCK, KOVA_OPEN_CREATE_LOCK };

// First member of a heap job that can outlive its caller. Unlike a borrow,
// neither its inputs nor its result may point into the caller's storage.
struct kova_disk_owned {
    void (*run)(void *);
    // Does the whole job without waiting, or nothing and gives false. NULL for one that can't.
    bool (*now)(void *);
    void (*discard)(void *);
    struct kova_word_lock *lock;
    struct kova_waiter *waiter;
    const struct kova_stop *stop;
    bool done, abandoned;
};

// A name in a directory being listed, and its kind.
struct kova_dir_name {
    kova_string name;
    uint8_t kind;
};

static int kova_dir_name_order(const void *a, const void *b) {
    return kova_cmp_string(((const struct kova_dir_name *)a)->name, ((const struct kova_dir_name *)b)->name);
}

static void kova_dir_names_free(struct kova_dir_name *items, size_t n) {
    for (size_t i = 0; i < n; i++) kova_drop_string(&items[i].name);
    free(items);
}

// One level of a walk. `dir` is the real disk's open directory, or `node` is the
// simulated disk's stable node number. `path` is for display, never for descent.
struct kova_walk_dir {
    struct kova_walk_dir *parent;
    void *dir;
    size_t node;
    kova_string path;
    struct kova_dir_name *names;
    size_t count, next, depth;
};

// Lists the directory `name` into `*level`, its names sorted by bytes: one of the directory
// `level->parent` is at, through no link, or the root of a walk where that is NULL. Gives 0, the stop's
// reason, or the failure. No disk: 4, another failure.
KOVA_SYS uint8_t kova_walk_real_dir(struct kova_walk_dir *level, kova_string name, const struct kova_stop *stop, const char *at);
// Closes the directory of `level`, if one is open. No disk: does nothing.
KOVA_SYS void kova_walk_real_close(struct kova_walk_dir *level);
// Removes the file `name` from the open directory `dir`; a failure is ignored. No disk: does nothing.
KOVA_SYS void kova_real_unlink(int32_t dir, kova_string name, const char *at);
// The `i`-th variable of the program's environment into `*name` and `*value`, views, and 0; 1 for an
// entry with no name, which nothing reads; 2 past the last. No environment: 2.
KOVA_SYS uint8_t kova_real_env_at(size_t i, kova_string *name, kova_string *value);
