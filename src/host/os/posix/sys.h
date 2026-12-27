// What Linux and macOS each supply to `os/posix/`, in `os/linux/` and `os/darwin/`.
//
// By `system.h`: `KOVA_HOST_FD_DIR`, the directory of the process's descriptors; `KOVA_HOST_LOOK`, how to open a
// path only to look at it; `KOVA_HOST_SINCE_BOOT`, the clock that counts from the boot.

// ---- the launch ----
// Takes the launch state for the command word `command`. The system's constructor calls it, as each
// C library has its own way to the program's arguments there.
static void kovac_host_take_launch(const char *command);
// Keeps what names this executable, where the path may name another later; false without memory.
static bool kovac_host_keep_self(void);

// ---- starting a process ----
// What a tool under observation is started with: an `argv`, streams and descriptors as `kovac_host_spawn`'s.
struct launcher {
    const char *exe, *cwd;
    char **argv, **envp;
    const int32_t *stdio, *keep;
    size_t stdio_len, keep_len;
    void *trace;
    bool group;
    int error;
};

// Starts it stopped, its observer `trace` to let it go on: errno, the launcher's own in `error`.
static int launch_stopped(struct launcher *l, int32_t *pid);
// Adds what else the child is to inherit, and the flags for it.
static int kovac_host_inherit(posix_spawn_file_actions_t *actions, const int32_t *stdio, size_t stdio_len, short *spawn_flags);
// Leaves descriptor `fd` open in the child, at its number.
static int kovac_host_keep_open(posix_spawn_file_actions_t *actions, int fd);

// ---- files ----
// Whether the file system is on a disk of this machine, or its memory, and has the timestamps of one.
static bool local_volume(const struct statfs *fs);
// The boot's 36-character UUID and a NUL.
static bool kovac_host_boot_id(uint8_t *id, size_t len);

// ---- a crash ----
// Whether the signal is known to be sent (`raise()` too), not a fault: it has no address then.
static bool crash_sent(int sig, const siginfo_t *info);
