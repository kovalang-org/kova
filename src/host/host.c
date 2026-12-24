// The system calls behind `host/*.kova`, and the parts that must run where Kova code can't:
// before the runtime starts (the launch state), in a signal handler (the signal scope), and
// the macOS parent guard. Each function is one step; the order and the policy are Kova's.
#define _GNU_SOURCE
#include "host.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/filter.h>
#include <sched.h>
#include <sys/mman.h>
#include <linux/magic.h>
#include <sys/vfs.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#define KOVA_HOST_FD_DIR "/proc/self/fd"
#else
#include <mach-o/loader.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <sys/proc_info.h>
#include <sys/event.h>
#define KOVA_HOST_FD_DIR "/dev/fd"
extern int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int size);
extern int proc_pidpath(int pid, void *buffer, uint32_t size);

// The kernel's path of the file this process runs. Not `_NSGetExecutablePath`: that names the
// link it was run by, which an update moves to another version.
static bool kova_host_own_path(char path[PROC_PIDPATHINFO_MAXSIZE]) {
    return proc_pidpath(getpid(), path, PROC_PIDPATHINFO_MAXSIZE) > 0;
}
#endif

extern char **environ;

#define NATIVE_HELPER "--internal-native-helper"

#if defined(__GLIBC__)
// The compiler and its exec helpers link the private heap. Its startup
// options belong to the user's runtime, not to every process on the way to
// it. Bracket the bundled heap's priority-101 constructor; restore the
// original vector before any command, loaded runtime or child sees it.
//
// What the heap sees instead is one choice of the compiler's own. It asks for huge pages 1 GiB at
// a time, and a page fault there that finds no free 2 MiB block stops to compact memory, mostly in
// vain: a third of the compiler's time on a host whose memory is fragmented. So it asks only where
// Linux has that 1 GiB free in such blocks now. The choice is the heap's, not the process's: no
// child inherits it, and a program the compiler runs in memory has a heap of its own.
//
// Without huge pages, the in-memory helper's heap also gives each page back as it is freed. Loading
// the image leaves several times its size free, and each test is forked from there: a fork copies the
// page table entry of every page still resident, and the test's exit takes each one down again. A
// huge page is one entry, and keeping it saves the faults of touching the memory again. Kept whole: by
// default the heap gives back what has been free for 10 ms, so a helper slow to load would split its
// huge pages, and each fork copy the entries of what is left of them.
static size_t free_huge_pages(void) {
    // `Node 0, zone   Normal   34476  65000 ...`: the free blocks of 1, 2, 4 ... pages.
    char text[8192];
    const int fd = open("/proc/buddyinfo", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    size_t len = 0;
    for (ssize_t n; len < sizeof text - 1 && (n = read(fd, text + len, sizeof text - 1 - len)) > 0;) len += (size_t)n;
    close(fd);
    text[len] = 0;
    size_t pages = 0;
    for (char *at = text; (at = strstr(at, "zone")) != NULL;) {
        at += strlen("zone");
        at += strspn(at, " ");
        at += strcspn(at, " \n");
        for (int order = 0; *(at += strspn(at, " ")) >= '0' && *at <= '9'; order++) {
            const size_t blocks = strtoul(at, &at, 10);
            if (order >= 9) pages += blocks << (order - 9);
        }
    }
    return pages;
}

// Whether a heap that asks can get them: never with pages over 4 KiB, where mimalloc doesn't ask, nor
// where the process inherited a refusal or the system refuses. Unread, as in a sandbox without /sys, it
// is taken to allow them.
static bool huge_pages_allowed(void) {
    if (sysconf(_SC_PAGESIZE) != 4096 || prctl(PR_GET_THP_DISABLE, 0, 0, 0, 0) > 0) return false;
    char text[64];
    const int fd = open("/sys/kernel/mm/transparent_hugepage/enabled", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return true;
    const ssize_t n = read(fd, text, sizeof text - 1);
    close(fd);
    text[n > 0 ? n : 0] = 0;
    return strstr(text, "[never]") == NULL;
}

static char **launch_environment;
static void compiler_heap_environment(int argc, char **argv, char **envp) {
    (void)envp;
    static char *asks[] = {NULL};
    static char *never_asks[] = {"MIMALLOC_ALLOW_THP=0", NULL};
    static char *gives_back[] = {"MIMALLOC_ALLOW_THP=0", "MIMALLOC_PURGE_DELAY=0", NULL};
    static char *keeps[] = {"MIMALLOC_PURGE_DELAY=-1", NULL};
    launch_environment = environ;
    const bool ready = free_huge_pages() >= 512;
    const bool helper = argc > 1 && strcmp(argv[1], NATIVE_HELPER) == 0;
    if (helper) environ = ready && huge_pages_allowed() ? keeps : gives_back;
    else environ = ready ? asks : never_asks;
}
__attribute__((used, section(".init_array.00100")))
static void (*const before_heap)(int, char **, char **) = compiler_heap_environment;

__attribute__((constructor(102))) static void restore_environment(void) {
    environ = launch_environment;
}
#endif

static const int kova_host_signals[3] = {SIGPIPE, SIGIO, SIGCHLD};

static struct {
    int32_t status;
    uint8_t mask;
    uint8_t unopened;
    int32_t *fds;
    size_t count;
    char *exe;
} kova_host_launch = {-1, 0, 0, NULL, 0, NULL};

static int kova_host_ascending(const void *a, const void *b) {
    const int32_t x = *(const int32_t *)a, y = *(const int32_t *)b;
    return (x > y) - (x < y);
}

// Reads the descriptor directory; `visit` sees each descriptor but the directory's own. -1
// where it can't be read.
static int kova_host_each_fd(void (*visit)(int32_t fd, void *ctx), void *ctx) {
    DIR *dir = opendir(KOVA_HOST_FD_DIR);
    if (dir == NULL) return -1;
    const int own = dirfd(dir);
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        char *end;
        errno = 0;
        const long fd = strtol(entry->d_name, &end, 10);
        if (end == entry->d_name || *end != 0 || errno != 0 || fd < 0 || fd > INT32_MAX || fd == own) continue;
        visit((int32_t)fd, ctx);
    }
    closedir(dir);
    return 0;
}

struct kova_host_kept {
    int32_t *fds;
    size_t count, room;
    bool failed;
};

static void kova_host_keep_inherited(int32_t fd, void *ctx) {
    struct kova_host_kept *k = ctx;
    if (fd < 3 || k->failed) return;
    const int flags = fcntl(fd, F_GETFD);
    if (flags < 0) {
        k->failed = true;
        return;
    }
    if (flags & FD_CLOEXEC) return;
    if (k->count == k->room) {
        k->room = k->room ? 2 * k->room : 16;
        int32_t *grown = realloc(k->fds, k->room * sizeof *grown);
        if (grown == NULL) {
            k->failed = true;
            return;
        }
        k->fds = grown;
    }
    k->fds[k->count++] = fd;
}

// Before the runtime starts, whose start-up changes what is taken here (an ignored SIGCHLD
// becomes the default, SIGPIPE gets a handler, descriptors open): SIGCHLD made waitable for
// every command, and for one that starts programs, which signals were ignored, the inherited
// descriptors that stay open across exec, and `/dev/null` in each standard stream's slot that
// came closed, so nothing opened later takes it. The helpers `kova` runs itself as take
// nothing: they restore a launch state of their own.
static bool kova_host_starts_programs(const char *command) {
    return strcmp(command, "run") == 0 || strcmp(command, "test") == 0 ||
           strcmp(command, "--internal-llvm-tests") == 0;
}

static bool kova_host_helper(const char *command) {
    return strcmp(command, "--internal-exec-file") == 0 || strcmp(command, "--internal-exec-qemu") == 0 ||
           strcmp(command, NATIVE_HELPER) == 0 || strcmp(command, "--internal-parent-guard") == 0;
}

#if defined(__linux__) && !defined(__GLIBC__)
// The command word, argv[1], from `/proc/self/cmdline`: musl, which a static Linux executable
// links, calls a constructor without the program's arguments. Empty where it can't be read.
static const char *kova_host_command(char *line, size_t room) {
    const int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return "";
    size_t used = 0;
    while (used < room - 1) {
        const ssize_t n = read(fd, line + used, room - 1 - used);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        used += (size_t)n;
    }
    close(fd);
    line[used] = 0;
    const size_t first = strnlen(line, used);
    return first + 1 < used ? line + first + 1 : "";
}
#endif

__attribute__((constructor)) static void kova_host_capture(int argc, char **argv, char **envp) {
    (void)envp;
#if defined(__linux__) && !defined(__GLIBC__)
    (void)argc;
    (void)argv;
    char line[PATH_MAX + 64];
    const char *command = kova_host_command(line, sizeof line);
#else
    // glibc and macOS's dyld give a constructor the program's arguments.
    const char *command = argc > 1 && argv != NULL && argv[1] != NULL ? argv[1] : "";
#endif
#if defined(__GLIBC__)
    // Only the loaded program should start a runtime in the native helper.
    // In particular it must not see the compiler's signal handlers or have
    // its inherited descriptors opened by the compiler's runtime first.
    extern uint8_t kova_early_helper(int32_t, char **) __attribute__((weak));
    if (kova_early_helper && strcmp(command, NATIVE_HELPER) == 0)
        _exit(kova_early_helper(argc, argv));
#endif
    if (kova_host_helper(command)) return;
    uint8_t mask = 0;
    for (int i = 0; i < 3; i++) {
        struct sigaction action;
        if (sigaction(kova_host_signals[i], NULL, &action) != 0) continue;
        const bool ignored = action.sa_handler == SIG_IGN;
        if (ignored) mask |= (uint8_t)(1u << i);
        // Tools as well as programs must be waitable, for the compiler's whole life.
        if (kova_host_signals[i] == SIGCHLD && (ignored || (action.sa_flags & SA_NOCLDWAIT))) {
            struct sigaction dfl;
            memset(&dfl, 0, sizeof dfl);
            dfl.sa_handler = SIG_DFL;
            sigemptyset(&dfl.sa_mask);
            sigaction(SIGCHLD, &dfl, NULL);
        }
    }
    if (!kova_host_starts_programs(command)) return;
    kova_host_launch.mask = mask;
    kova_host_launch.status = 1;
#ifndef __linux__
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (!kova_host_own_path(path)) return;
    kova_host_launch.exe = strdup(path);
    if (kova_host_launch.exe == NULL) return;
#endif
    kova_host_launch.status = 2;
    struct kova_host_kept kept = {NULL, 0, 0, false};
    if (kova_host_each_fd(kova_host_keep_inherited, &kept) != 0 || kept.failed) {
        free(kept.fds);
        return;
    }
    for (int i = 0; i < 3; i++) {
        if (fcntl(i, F_GETFD) >= 0) continue;
        kova_host_launch.unopened |= (uint8_t)(1u << i);
        if (open("/dev/null", O_RDWR | O_CLOEXEC) != i) {
            free(kept.fds);
            return;
        }
    }
    qsort(kept.fds, kept.count, sizeof *kept.fds, kova_host_ascending);
    kova_host_launch.fds = kept.fds;
    kova_host_launch.count = kept.count;
    kova_host_launch.status = 0;
}

int32_t kova_host_launch_status(void) {
    return kova_host_launch.status;
}

uint8_t kova_host_launch_mask(void) {
    return kova_host_launch.mask;
}

uint8_t kova_host_launch_unopened(void) {
    return kova_host_launch.unopened;
}

size_t kova_host_launch_fd_count(void) {
    return kova_host_launch.count;
}

int32_t kova_host_launch_fd(size_t i) {
    return i < kova_host_launch.count ? kova_host_launch.fds[i] : -1;
}

// The system linker copies this reservation verbatim. Volatile keeps C
// from substituting the initial zeros for the post-link contents.
// ELF and Mach-O preserve this alignment in the linked file. The driver
// probes only these offsets, rather than searching the whole executable.
static const volatile struct {
    uint8_t tag[32], id[64];
} compiler_slot __attribute__((aligned(4096))) = {"Kova:compiler:v1Kova:content-id:", {0}};

void kova_host_compiler_slot(uint8_t *out) {
    const volatile uint8_t *slot = (const volatile uint8_t *)&compiler_slot;
    for (size_t i = 0; i < sizeof compiler_slot; i++) out[i] = slot[i];
}

// Linux: the file this process runs, even if its path names another since. macOS has no such
// name: that file's path as it started.
size_t kova_host_self(uint8_t *out, size_t out_len) {
#ifdef __linux__
    const char *exe = "/proc/self/exe";
#else
    const char *exe = kova_host_launch.exe;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (exe == NULL) {
        if (!kova_host_own_path(path)) return 0;
        exe = path;
    }
#endif
    const size_t n = strlen(exe);
    if (n <= out_len) memcpy(out, exe, n);
    return n;
}

// A new installation may already occupy the path returned by dyld. Compare
// the opened file with the vnode backing the main image, not its path.
bool kova_host_is_self(int32_t fd) {
#ifdef __linux__
    return kova_host_same_file(fd, "/proc/self/exe");
#else
    // The linker's name for the executable's header. dyld's image 0 can be an injected library.
    extern const struct mach_header_64 _mh_execute_header;
    const uint64_t address = (uintptr_t)&_mh_execute_header;
    struct proc_regionwithpathinfo region;
    if (proc_pidinfo(getpid(), PROC_PIDREGIONPATHINFO, address, &region, sizeof region) != (int)sizeof region ||
        region.prp_prinfo.pri_address != address) return false;
    const struct vinfo_stat *image = &region.prp_vip.vip_vi.vi_stat;
    struct stat opened;
    return fstat(fd, &opened) == 0 && (uint32_t)opened.st_dev == image->vst_dev && opened.st_ino == image->vst_ino;
#endif
}

void kova_host_set_launch_signal(int32_t which, bool ignored) {
    if (which < 0 || which > 2) return;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = ignored ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    sigaction(kova_host_signals[which], &action, NULL);
}

int32_t kova_host_fd_flags(int32_t fd) {
    const int flags = fcntl(fd, F_GETFD);
    return flags < 0 ? -1 : flags;
}

bool kova_host_cloexec(int32_t flags) {
    return (flags & FD_CLOEXEC) != 0;
}

void kova_host_close(int32_t fd) {
    close(fd);
}

int32_t kova_host_close_range(int32_t first, int32_t last) {
#if defined(__linux__) && defined(SYS_close_range)
    const unsigned int end = last == -1 ? ~0u : (unsigned int)last;
    if (syscall(SYS_close_range, (unsigned int)first, end, 0u) == 0) return 0;
    return errno == ENOSYS || errno == EPERM || errno == EACCES ? 1 : 2;
#else
    (void)first;
    (void)last;
    return 1;
#endif
}

struct kova_host_listed {
    int32_t *out;
    size_t room, count;
};

static void kova_host_list(int32_t fd, void *ctx) {
    struct kova_host_listed *l = ctx;
    if (l->count < l->room) l->out[l->count] = fd;
    l->count++;
}

int64_t kova_host_open_fds(int32_t *out, size_t out_len) {
    struct kova_host_listed listed = {out, out_len, 0};
    if (kova_host_each_fd(kova_host_list, &listed) != 0) return -1;
    return (int64_t)listed.count;
}

// The words, NUL-separated, as a NULL-ended array of pointers into a copy; NULL where memory ran out.
static char **kova_host_words(const uint8_t *words, size_t words_len, size_t count, char **copy) {
    *copy = malloc(words_len + 1);
    char **argv = calloc(count + 1, sizeof *argv);
    if (*copy == NULL || argv == NULL) {
        free(*copy);
        free(argv);
        return NULL;
    }
    memcpy(*copy, words, words_len);
    (*copy)[words_len] = 0;
    char *at = *copy;
    for (size_t i = 0; i < count; i++) {
        argv[i] = at;
        at += strlen(at) + 1;
    }
    argv[count] = NULL;
    return argv;
}

int32_t kova_host_exec(const uint8_t *words, size_t words_len, size_t count) {
    char *copy;
    char **argv = kova_host_words(words, words_len, count, &copy);
    if (argv == NULL) return ENOMEM;
    execve(argv[0], argv + 1, environ);
    const int err = errno;
    free(argv);
    free(copy);
    return err;
}

#define KOVA_HOST_ERRNO(name) \
    case E##name: text = #name; break;

size_t kova_host_errno_name(int32_t err, uint8_t *out, size_t out_len) {
    const char *text = NULL;
    switch (err) {
        KOVA_HOST_ERRNO(PERM)
        KOVA_HOST_ERRNO(NOENT)
        KOVA_HOST_ERRNO(SRCH)
        KOVA_HOST_ERRNO(INTR)
        KOVA_HOST_ERRNO(IO)
        KOVA_HOST_ERRNO(NXIO)
        case E2BIG: text = "2BIG"; break;
        KOVA_HOST_ERRNO(NOEXEC)
        KOVA_HOST_ERRNO(BADF)
        KOVA_HOST_ERRNO(CHILD)
        KOVA_HOST_ERRNO(AGAIN)
        KOVA_HOST_ERRNO(NOMEM)
        KOVA_HOST_ERRNO(ACCES)
        KOVA_HOST_ERRNO(FAULT)
        KOVA_HOST_ERRNO(BUSY)
        KOVA_HOST_ERRNO(EXIST)
        KOVA_HOST_ERRNO(XDEV)
        KOVA_HOST_ERRNO(NODEV)
        KOVA_HOST_ERRNO(NOTDIR)
        KOVA_HOST_ERRNO(ISDIR)
        KOVA_HOST_ERRNO(INVAL)
        KOVA_HOST_ERRNO(NFILE)
        KOVA_HOST_ERRNO(MFILE)
        KOVA_HOST_ERRNO(NOTTY)
        KOVA_HOST_ERRNO(TXTBSY)
        KOVA_HOST_ERRNO(FBIG)
        KOVA_HOST_ERRNO(NOSPC)
        KOVA_HOST_ERRNO(DQUOT)
        KOVA_HOST_ERRNO(SPIPE)
        KOVA_HOST_ERRNO(ROFS)
        KOVA_HOST_ERRNO(MLINK)
        KOVA_HOST_ERRNO(PIPE)
        KOVA_HOST_ERRNO(NAMETOOLONG)
        KOVA_HOST_ERRNO(NOSYS)
        KOVA_HOST_ERRNO(LOOP)
#ifdef ELIBBAD
        KOVA_HOST_ERRNO(LIBBAD)
#endif
#ifdef EBADARCH
        KOVA_HOST_ERRNO(BADARCH)
#endif
#ifdef EBADEXEC
        KOVA_HOST_ERRNO(BADEXEC)
#endif
#ifdef EBADMACHO
        KOVA_HOST_ERRNO(BADMACHO)
#endif
        default: break;
    }
    char number[24];
    if (text == NULL) {
        snprintf(number, sizeof number, "%d", (int)err);
        text = number;
    }
    const size_t n = strlen(text);
    if (n <= out_len) memcpy(out, text, n);
    return n;
}

int32_t kova_host_errno_code(int32_t which) {
    return which == 0 ? ENOENT : which == 1 ? EACCES : ENOTDIR;
}

void kova_host_write_stderr(const uint8_t *text, size_t text_len) {
    while (text_len > 0) {
        const ssize_t n = write(STDERR_FILENO, text, text_len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return;
        }
        text += n;
        text_len -= (size_t)n;
    }
}

_Noreturn void kova_host_exit(int32_t status) {
    _exit(status);
}

int32_t kova_host_pid(void) {
    return (int32_t)getpid();
}

#ifndef __linux__
// What a child writes to its parent's guard: itself, and the process it dies with.
struct kova_host_record {
    uint64_t started;
    int32_t pid;
    int32_t parent;
};

// When process `pid` started, in microseconds since the epoch: with the pid, a process no
// other is. 0 when it has exited.
static uint64_t kova_host_started_at(int32_t pid) {
    // `struct proc_bsdinfo` (`PROC_PIDTBSDINFO`): 136 bytes, its start time's seconds at
    // byte 120 and microseconds at 128.
    uint64_t info[17];
    if (proc_pidinfo(pid, 3, 0, info, sizeof info) != (int)sizeof info) return 0;
    return info[15] * 1000000u + info[16];
}
#endif

int32_t kova_host_hold(int32_t parent, int32_t guard, bool keep_open) {
#ifdef __linux__
    (void)guard;
    (void)keep_open;
    if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0) return 1;
    return getppid() == parent ? 0 : 2;
#else
    int32_t result = 0;
    const struct kova_host_record record = {kova_host_started_at(getpid()), (int32_t)getpid(), parent};
    if (record.started == 0) result = 1;
    // One write of less than `PIPE_BUF` bytes: whole, never mixed with another child's.
    while (result == 0 && write(guard, &record, sizeof record) != (ssize_t)sizeof record) {
        if (errno != EINTR) result = 1;
    }
    // After the write: a parent that ends from here on finds this process in the guard's pipe.
    if (result == 0 && getppid() != parent) result = 2;
    if (!keep_open) close(guard);
    return result;
#endif
}

#ifdef __linux__
int32_t kova_host_guard(void) {
    return -1;
}

_Noreturn void kova_host_guard_main(int32_t parent, int32_t pipe) {
    (void)parent;
    (void)pipe;
    _exit(125);
}
#else
static pthread_mutex_t kova_host_guard_lock = PTHREAD_MUTEX_INITIALIZER;
static int32_t kova_host_guard_pipe = -1;

// Starts this process's guard: the write end of its pipe, close-on-exec, which reports `EPIPE`
// rather than raising SIGPIPE should the guard be gone.
static int32_t kova_host_start_guard(void) {
    int fds[2];
    if (pipe(fds) != 0) return -1;
    for (int i = 0; i < 2; i++) fcntl(fds[i], F_SETFD, FD_CLOEXEC);
    int32_t result = -1;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    char exe[PROC_PIDPATHINFO_MAXSIZE];
    if (fcntl(fds[1], F_SETNOSIGPIPE, 1) != 0 || !kova_host_own_path(exe) ||
        posix_spawn_file_actions_init(&actions) != 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    // Its read end and nothing else, whatever another thread opens meanwhile; no standard
    // stream of the parent's, so a reader of the parent's output never waits for the guard.
    bool ready = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP) == 0 &&
                 posix_spawnattr_setpgroup(&attr, 0) == 0 &&
                 posix_spawn_file_actions_addinherit_np(&actions, fds[0]) == 0;
    for (int i = 0; ready && i < 3; i++)
        ready = posix_spawn_file_actions_addopen(&actions, i, "/dev/null", O_RDWR, 0) == 0;
    char parent_text[16], fd_text[16];
    snprintf(parent_text, sizeof parent_text, "%d", (int)getpid());
    snprintf(fd_text, sizeof fd_text, "%d", fds[0]);
    char *argv[] = {"kova:parent-guard", "--internal-parent-guard", parent_text, fd_text, NULL};
    char *no_env[] = {NULL};
    pid_t pid;
    if (ready && posix_spawn(&pid, exe, &actions, &attr, argv, no_env) == 0) result = fds[1];
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[0]);
    if (result < 0) close(fds[1]);
    return result;
}

int32_t kova_host_guard(void) {
    pthread_mutex_lock(&kova_host_guard_lock);
    if (kova_host_guard_pipe == -1) kova_host_guard_pipe = kova_host_start_guard();
    const int32_t pipe = kova_host_guard_pipe;
    pthread_mutex_unlock(&kova_host_guard_lock);
    return pipe;
}

struct kova_host_held {
    int32_t pid, parent;
    uint64_t started;
};

static struct {
    struct kova_host_held *items;
    size_t count, room;
} kova_host_held;

// Has the kqueue `kq` report process `pid`'s exit, without reaping it; false when it has exited already.
static bool kova_host_await_exit(int kq, int32_t pid) {
    struct kevent change;
    EV_SET(&change, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    return kevent(kq, &change, 1, NULL, 0, NULL) == 0;
}

// Kills held child `h` if it still runs: its pid may be another process's once it has ended.
static void kova_host_kill_held(struct kova_host_held h) {
    if (kova_host_started_at(h.pid) == h.started) kill(h.pid, SIGKILL);
}

// Reads the records in the pipe and awaits each child's exit; false at end of file. A child
// that dies with a process other than `parent` that isn't held has outlived it: killed at once.
static bool kova_host_take(int pipe, int kq, int32_t parent) {
    struct kova_host_record records[64];
    for (;;) {
        const ssize_t n = read(pipe, records, sizeof records);
        if (n == 0) return false;
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno == EAGAIN;
        }
        for (size_t i = 0; i < (size_t)n / sizeof records[0]; i++) {
            const struct kova_host_record r = records[i];
            if (!kova_host_await_exit(kq, r.pid)) continue;
            if (kova_host_started_at(r.pid) != r.started) {
                struct kevent change;
                EV_SET(&change, (uintptr_t)r.pid, EVFILT_PROC, EV_DELETE, 0, 0, NULL);
                kevent(kq, &change, 1, NULL, 0, NULL);
                continue;
            }
            if (kova_host_held.count == kova_host_held.room) {
                kova_host_held.room = kova_host_held.room ? 2 * kova_host_held.room : 64;
                struct kova_host_held *grown = realloc(kova_host_held.items, kova_host_held.room * sizeof *grown);
                if (grown == NULL) _exit(0);
                kova_host_held.items = grown;
            }
            const struct kova_host_held h = {r.pid, r.parent, r.started};
            kova_host_held.items[kova_host_held.count++] = h;
            if (h.parent == parent) continue;
            bool alive = false;
            for (size_t j = 0; j < kova_host_held.count; j++) alive = alive || kova_host_held.items[j].pid == h.parent;
            if (!alive) kova_host_kill_held(h);
        }
    }
}

// The parent has ended: kills every child that holds a lifeline and is still running.
static _Noreturn void kova_host_guard_end(int pipe, int kq, int32_t parent) {
    kova_host_take(pipe, kq, parent);
    for (size_t i = 0; i < kova_host_held.count; i++) kova_host_kill_held(kova_host_held.items[i]);
    _exit(0);
}

_Noreturn void kova_host_guard_main(int32_t parent, int32_t pipe) {
    const int kq = kqueue();
    if (kq < 0) _exit(0);
    // A parent gone before its exit could be awaited ends what has come.
    if (!kova_host_await_exit(kq, parent) || getppid() != parent) kova_host_guard_end(pipe, kq, parent);
    if (fcntl(pipe, F_SETFL, O_NONBLOCK) != 0) _exit(0);
    struct kevent change;
    EV_SET(&change, (uintptr_t)pipe, EVFILT_READ, EV_ADD, 0, 0, NULL);
    if (kevent(kq, &change, 1, NULL, 0, NULL) != 0) _exit(0);
    for (;;) {
        struct kevent events[16];
        const int n = kevent(kq, NULL, 0, events, 16, NULL);
        if (n < 0) {
            if (errno == EINTR) continue;
            _exit(0);
        }
        for (int i = 0; i < n; i++) {
            if (events[i].filter == EVFILT_READ) {
                // End of file: no writer is left, the parent included.
                if (!kova_host_take(pipe, kq, parent)) kova_host_guard_end(pipe, kq, parent);
            } else if (events[i].ident == (uintptr_t)parent) {
                kova_host_guard_end(pipe, kq, parent);
            } else {
                const int32_t gone = (int32_t)events[i].ident;
                for (size_t j = 0; j < kova_host_held.count; j++) {
                    if (kova_host_held.items[j].pid != gone) continue;
                    kova_host_held.items[j] = kova_host_held.items[--kova_host_held.count];
                    break;
                }
                // Its children die with it; each one's own exit then ends its children.
                for (size_t j = 0; j < kova_host_held.count; j++)
                    if (kova_host_held.items[j].parent == gone) kova_host_kill_held(kova_host_held.items[j]);
            }
        }
    }
}
#endif

void kova_host_core_limit_filter(void) {
#ifdef __linux__
#if defined(__x86_64__)
    const uint32_t arch = 0xc000003e;
#else
    const uint32_t arch = 0xc00000b7;
#endif
    // Fails `setrlimit` and `prlimit64` setting RLIMIT_CORE with EPERM, allows every other
    // call. Offsets into `struct seccomp_data`: `nr` 0, `arch` 4, `args[i]` 16 + 8i, low half first.
    struct sock_filter insns[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 4),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 0, 11),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 0),
#ifdef SYS_setrlimit
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_setrlimit, 7, 0),
#else
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0xffffffff, 7, 0),
#endif
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_prlimit64, 0, 8),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 32),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 2),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 36),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 4, 0),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 24),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, RLIMIT_CORE, 3, 2),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 16),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, RLIMIT_CORE, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
    };
    struct sock_fprog prog = {sizeof insns / sizeof insns[0], insns};
    // Without the filter qemu-user still runs, and dumps as before.
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0) prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
#endif
}

size_t kova_host_environ_count(void) {
    size_t n = 0;
    while (environ[n] != NULL) n++;
    return n;
}

size_t kova_host_environ_entry(size_t i, uint8_t *out, size_t out_len) {
    const size_t n = strlen(environ[i]);
    if (n <= out_len) memcpy(out, environ[i], n);
    return n;
}

// ---- children ----

static sigset_t kova_host_start_mask;
static struct rlimit kova_host_start_files;
static bool kova_host_have_files;

// The signal mask and the open-file limit this process started with, before the runtime's
// start-up, which raises the limit on macOS.
__attribute__((constructor)) static void kova_host_take_mask(void) {
    sigprocmask(SIG_SETMASK, NULL, &kova_host_start_mask);
    kova_host_have_files = getrlimit(RLIMIT_NOFILE, &kova_host_start_files) == 0;
}

static atomic_flag kova_host_batch_active = ATOMIC_FLAG_INIT;

int32_t kova_host_batch_enter(const uint8_t *path, size_t path_len) {
    if (path_len == 0) return -ENOENT;
    if (memchr(path, 0, path_len) != NULL) return -EINVAL;
    char *name = strndup((const char *)path, path_len);
    if (name == NULL) return -ENOMEM;
    if (atomic_flag_test_and_set(&kova_host_batch_active)) {
        free(name);
        return -EBUSY;
    }
    int fd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int err = 0;
    if (fd < 0) {
        err = errno;
    } else if (chdir(name) != 0) {
        err = errno;
        close(fd);
    }
    free(name);
    if (err == 0) return fd;
    atomic_flag_clear(&kova_host_batch_active);
    return -err;
}

int32_t kova_host_batch_restore(int32_t saved) {
    const int err = fchdir(saved) == 0 ? 0 : errno;
    close(saved);
    if (err == 0) atomic_flag_clear(&kova_host_batch_active);
    return err;
}

void kova_host_restore_open_files(void) {
    struct rlimit now;
    if (!kova_host_have_files || getrlimit(RLIMIT_NOFILE, &now) != 0) return;
    if (now.rlim_cur == kova_host_start_files.rlim_cur) return;
    now.rlim_cur = kova_host_start_files.rlim_cur;
    setrlimit(RLIMIT_NOFILE, &now);
}

#ifdef __linux__
static int inherit_fd(int from, int to) {
    if (from != to) return dup2(from, to) < 0 ? errno : 0;
    int flags = syscall(SYS_fcntl, from, F_GETFD);
    if (flags < 0 || syscall(SYS_fcntl, from, F_SETFD, flags & ~FD_CLOEXEC) < 0) return errno;
    return 0;
}

struct launcher {
    const char *exe, *cwd;
    char **argv, **envp;
    const int32_t *stdio, *keep;
    size_t stdio_len, keep_len;
    bool group;
    void *trace;
    int error;
};

// As in posix_spawn, only the caller sleeps. The launcher has its own
// stack, descriptors, signal dispositions and cwd. Until exec it shares
// the caller's memory (including TLS), so use only signal-safe operations.
static int launch_tool(void *arg) {
    struct launcher *l = arg;
    int err;
    // libc hides its thread signals from sigaction and pthread_sigmask.
    // No inherited handler may run on shared memory, even for those signals.
    // Linux x86-64 and arm64 use a 64-bit kernel signal set.
    struct kernel_action {
        void (*handler)(int);
        unsigned long flags;
        void (*restorer)(void);
        uint64_t mask;
    } old, reset = {0};
    for (int sig = 1; sig < NSIG; sig++) {
        if (sig == SIGKILL || sig == SIGSTOP) continue;
        if (syscall(SYS_rt_sigaction, sig, NULL, &old, sizeof old.mask) < 0 ||
            (old.handler != SIG_IGN && old.handler != SIG_DFL &&
             syscall(SYS_rt_sigaction, sig, &reset, NULL, sizeof reset.mask) < 0)) {
            err = errno;
            goto failed;
        }
    }
    if ((l->group && setpgid(0, 0) < 0) || (l->cwd != NULL && chdir(l->cwd) < 0)) {
        err = errno;
        goto failed;
    }
    for (size_t i = 0; i < l->keep_len; i++) {
        if ((err = inherit_fd(l->keep[i], l->keep[i])) != 0) goto failed;
    }
    for (size_t i = 0; i < l->stdio_len && i < 3; i++) {
        int from = l->stdio[i];
        if (from == -1) continue;
        if (from == -2) {
            syscall(SYS_close, (int)i);
            continue;
        }
        if (from == -3) {
            from = syscall(SYS_openat, AT_FDCWD, "/dev/null", O_RDWR, 0);
            if (from < 0) {
                err = errno;
                goto failed;
            }
        }
        err = inherit_fd(from, (int)i);
        if (l->stdio[i] == -3 && from != (int)i) syscall(SYS_close, from);
        if (err != 0) goto failed;
    }
    if (sigprocmask(SIG_SETMASK, &kova_host_start_mask, NULL) == 0) {
        err = kova_host_trace_stop(l->trace);
        if (err != 0) goto failed;
        execve(l->exe, l->argv, l->envp);
    }
    err = errno;
failed:
    l->error = err;
    return 127;
}

// Don't copy the compiler's page tables for every observed tool. CLONE_VFORK
// keeps the prepared arguments and error slot live until exec or exit.
static int launch_stopped(struct launcher *l, int32_t *pid) {
    if (strchr(l->exe, '/') == NULL) return EINVAL;
    const size_t room = 65536;
    char *stack = mmap(NULL, room, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED) return errno;
    uint64_t blocked = UINT64_MAX, previous;
    int err = 0;
    if (syscall(SYS_rt_sigprocmask, SIG_BLOCK, &blocked, &previous, sizeof blocked) < 0) {
        err = errno;
    } else {
        // The child also borrows errno. Avoid libc cancellation points in
        // its descriptor setup and restore our TLS before unblocking signals.
        int saved = errno;
        *pid = clone(launch_tool, stack + room, CLONE_VM | CLONE_VFORK | SIGCHLD, l);
        if (*pid < 0) err = errno;
        errno = saved;
        syscall(SYS_rt_sigprocmask, SIG_SETMASK, &previous, NULL, sizeof previous);
    }
    munmap(stack, room);
    return err;
}
#endif

#ifdef __APPLE__
// macOS opens no pipe, socket or temporary file close-on-exec in one step, so a child another
// thread starts meanwhile would keep it: a test's reader would then wait for another test. A
// command that starts programs knows what each child gets instead, whatever the flags: the
// standard streams and the descriptors `kova` was started with, as far as they are open past
// exec now, and those the caller keeps.
static int kova_host_inherit(posix_spawn_file_actions_t *actions, const int32_t *stdio, size_t stdio_len) {
    int err = 0;
    for (int i = 0; i < 3 && err == 0; i++) {
        const int flags = fcntl(i, F_GETFD);
        if (((size_t)i >= stdio_len || stdio[i] == -1) && flags >= 0 && !(flags & FD_CLOEXEC))
            err = posix_spawn_file_actions_addinherit_np(actions, i);
    }
    for (size_t i = 0; i < kova_host_launch.count && err == 0; i++) {
        const int flags = fcntl(kova_host_launch.fds[i], F_GETFD);
        if (flags >= 0 && !(flags & FD_CLOEXEC)) err = posix_spawn_file_actions_addinherit_np(actions, kova_host_launch.fds[i]);
    }
    return err;
}
#endif

int32_t kova_host_spawn(const uint8_t *words, size_t words_len, size_t count, const uint8_t *env, size_t env_len,
                        int64_t env_count, const uint8_t *cwd, size_t cwd_len, const int32_t *stdio, size_t stdio_len,
                        const int32_t *keep, size_t keep_len, bool group, const uint8_t *exe_path, size_t exe_len,
                        void *trace, int32_t *pid, int32_t *exec_error) {
    char *word_copy = NULL, *env_copy = NULL, *cwd_copy = NULL, *exe_copy = NULL;
    char **argv = kova_host_words(words, words_len, count, &word_copy);
    char **envp = environ;
    if (argv == NULL) return ENOMEM;
    if (env_count >= 0) {
        envp = kova_host_words(env, env_len, (size_t)env_count, &env_copy);
        if (envp == NULL) {
            free(argv);
            free(word_copy);
            return ENOMEM;
        }
    }
    int err = 0;
    if (cwd_len > 0) {
        cwd_copy = strndup((const char *)cwd, cwd_len);
        if (cwd_copy == NULL) {
            err = ENOMEM;
            goto words;
        }
    }
    if (exe_len > 0) {
        exe_copy = strndup((const char *)exe_path, exe_len);
        if (exe_copy == NULL) {
            err = ENOMEM;
            goto words;
        }
    }
    const char *exe = exe_copy != NULL ? exe_copy : argv[0];
    *exec_error = 0;
    if (trace) {
#ifdef __linux__
        struct launcher l = {exe, cwd_copy, argv, envp, stdio, keep, stdio_len, keep_len, group, trace, 0};
        err = launch_stopped(&l, pid);
        *exec_error = l.error;
#else
        err = ENOSYS;
#endif
        goto words;
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    if ((err = posix_spawn_file_actions_init(&actions)) != 0) goto words;
    if ((err = posix_spawnattr_init(&attr)) != 0) goto actions;
    short flags = POSIX_SPAWN_SETSIGMASK;
    if (group) flags |= POSIX_SPAWN_SETPGROUP;
#ifdef __APPLE__
    if (kova_host_launch.status == 0) {
        flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
        if ((err = kova_host_inherit(&actions, stdio, stdio_len)) != 0) goto attr;
    }
#endif
    if ((err = posix_spawnattr_setflags(&attr, flags)) != 0 ||
        (err = posix_spawnattr_setsigmask(&attr, &kova_host_start_mask)) != 0 ||
        (group && (err = posix_spawnattr_setpgroup(&attr, 0)) != 0))
        goto attr;
    if (cwd_copy != NULL && (err = posix_spawn_file_actions_addchdir_np(&actions, cwd_copy)) != 0) goto attr;
    for (size_t i = 0; i < keep_len; i++) {
#ifdef __linux__
        // Even dup2(fd, fd) here clears FD_CLOEXEC (a POSIX spawn file action).
        if ((err = posix_spawn_file_actions_adddup2(&actions, keep[i], keep[i])) != 0) goto attr;
#else
        if ((err = posix_spawn_file_actions_addinherit_np(&actions, keep[i])) != 0) goto attr;
#endif
    }
    for (size_t i = 0; i < stdio_len && i < 3; i++) {
        if (stdio[i] == -1) continue;
        if (stdio[i] == -2) err = posix_spawn_file_actions_addclose(&actions, (int)i);
        else if (stdio[i] == -3) err = posix_spawn_file_actions_addopen(&actions, (int)i, "/dev/null", O_RDWR, 0);
        else err = posix_spawn_file_actions_adddup2(&actions, stdio[i], (int)i);
        if (err != 0) goto attr;
    }
    pid_t child;
    err = strchr(exe, '/') != NULL ? posix_spawn(&child, exe, &actions, &attr, argv, envp)
                                   : posix_spawnp(&child, exe, &actions, &attr, argv, envp);
    if (err == 0) *pid = (int32_t)child;
attr:
    posix_spawnattr_destroy(&attr);
actions:
    posix_spawn_file_actions_destroy(&actions);
words:
    free(exe_copy);
    free(cwd_copy);
    free(argv);
    free(word_copy);
    if (envp != environ) {
        free(envp);
        free(env_copy);
    }
    return err;
}

int32_t kova_host_wait(int32_t pid, int32_t *status) {
    int s;
    for (;;) {
        if (waitpid(pid, &s, 0) > 0) {
            *status = s;
            return 0;
        }
        if (errno != EINTR) return errno;
    }
}

bool kova_host_exited(int32_t pid) {
    siginfo_t info = {0};
    return waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid != 0;
}

int32_t kova_host_wait_exited(int32_t pid) {
    siginfo_t info;
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) != 0) {
        if (errno != EINTR) return errno;
    }
    return 0;
}

int32_t kova_host_status_kind(int32_t status, int32_t *value) {
    if (WIFEXITED(status)) {
        *value = WEXITSTATUS(status);
        return 0;
    }
    if (WIFSIGNALED(status)) {
        *value = WTERMSIG(status);
        return 1;
    }
    if (WIFSTOPPED(status)) {
        *value = WSTOPSIG(status);
        return 2;
    }
    *value = 0;
    return 3;
}

int32_t kova_host_kill(int32_t pid, int32_t sig) {
    return kill(pid, sig) == 0 ? 0 : errno;
}

int32_t kova_host_signal_number(int32_t which) {
    static const int numbers[] = {SIGKILL, SIGTERM, SIGINT, SIGQUIT, SIGHUP, SIGPIPE, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP};
    return which >= 0 && which < (int32_t)(sizeof numbers / sizeof numbers[0]) ? numbers[which] : 0;
}

int32_t kova_host_pipe(int32_t *fds, size_t fds_len) {
    if (fds_len < 2) return EINVAL;
    int p[2];
#ifdef __linux__
    if (pipe2(p, O_CLOEXEC) != 0) return errno;
#else
    if (pipe(p) != 0) return errno;
    fcntl(p[0], F_SETFD, FD_CLOEXEC);
    fcntl(p[1], F_SETFD, FD_CLOEXEC);
#endif
    fds[0] = p[0];
    fds[1] = p[1];
    return 0;
}

int64_t kova_host_read(int32_t fd, uint8_t *out, size_t out_len) {
    for (;;) {
        const ssize_t n = read(fd, out, out_len);
        if (n >= 0) return n;
        if (errno != EINTR) return -errno;
    }
}

int32_t kova_host_exit_watch(int32_t pid) {
#ifdef __linux__
#ifdef SYS_pidfd_open
    const long fd = syscall(SYS_pidfd_open, pid, 0);
    if (fd >= 0) return (int32_t)fd;
    return errno == ESRCH ? -1 : -2;
#else
    (void)pid;
    return -2;
#endif
#else
    const int kq = kqueue();
    if (kq < 0) return -2;
    fcntl(kq, F_SETFD, FD_CLOEXEC);
    struct kevent change;
    EV_SET(&change, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    if (kevent(kq, &change, 1, NULL, 0, NULL) != 0) {
        const int err = errno;
        close(kq);
        return err == ESRCH ? -1 : -2;
    }
    return kq;
#endif
}

int64_t kova_host_ready(const int32_t *fds, size_t fds_len, int32_t exit_watch, int32_t timeout_ms) {
    if (fds_len > 30) return -EINVAL;
    struct pollfd p[32];
    size_t n = 0;
    for (size_t i = 0; i < fds_len; i++) p[n++] = (struct pollfd){fds[i], POLLIN, 0};
    if (exit_watch >= 0) p[n++] = (struct pollfd){exit_watch, POLLIN, 0};
    for (;;) {
        const int r = poll(p, (nfds_t)n, timeout_ms);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        int64_t ready = 0;
        for (size_t i = 0; i < fds_len; i++)
            if (p[i].revents != 0) ready |= (int64_t)1 << i;
        if (exit_watch >= 0 && p[fds_len].revents != 0) ready |= (int64_t)1 << 31;
        return ready;
    }
}

bool kova_host_subreaper(void) {
#ifdef __linux__
    return prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0;
#else
    return true;
#endif
}

uint64_t kova_host_cpu_ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

uint64_t kova_host_now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + (uint64_t)t.tv_nsec;
}

int64_t kova_host_now_ms(void) {
    return (int64_t)(kova_host_now_ns() / 1000000);
}

bool kova_host_usage(bool children, int64_t *times, size_t times_len) {
#ifdef __linux__
    struct rusage usage;
    if (times_len != 4 || getrusage(children ? RUSAGE_CHILDREN : RUSAGE_SELF, &usage) != 0) return false;
    times[0] = usage.ru_utime.tv_sec;
    times[1] = usage.ru_utime.tv_usec;
    times[2] = usage.ru_stime.tv_sec;
    times[3] = usage.ru_stime.tv_usec;
    return true;
#else
    (void)children;
    (void)times;
    (void)times_len;
    return false;
#endif
}

// ---- the signal scope ----

// The signals that end a process by default, caught while a scope is open. The terminal sends
// SIGINT and SIGQUIT to the whole process group, so the children in that group get them too:
// they are forwarded only to a child that leads a group of its own. TERM and HUP are forwarded
// to each child.
static const int kova_host_caught[4] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP};
static struct sigaction kova_host_caught_old[4];
static bool kova_host_caught_held[4];
// The first caught signal; 0 for none; UINT32_MAX once forgotten.
static _Atomic uint32_t kova_host_signalled;
#define KOVA_HOST_FORGOTTEN UINT32_MAX

// A slot: the pid in the low half (negative: a group leader), bit 32 once the first signal
// was forwarded to it; 0 for an empty slot.
#define KOVA_HOST_SLOTS 256
static _Atomic uint64_t kova_host_running[KOVA_HOST_SLOTS];
#define KOVA_HOST_FIRST ((uint64_t)1 << 32)

enum kova_host_delivery { KOVA_HOST_FIRST_DELIVERY, KOVA_HOST_LATER, KOVA_HOST_REPLAY };

static int32_t kova_host_slot_pid(uint64_t state) {
    return (int32_t)(uint32_t)state;
}

// Where `sig` goes for a child slot `pid`; 0 for nowhere.
static int32_t kova_host_target(int32_t pid, int sig, enum kova_host_delivery delivery) {
    if (pid == 0) return 0;
    if (sig == SIGTERM || sig == SIGHUP) return pid < 0 ? -pid : pid;
    if (pid > 0) return 0;
    // A child that calls setsid after exec may not have its own group yet: registration's
    // direct replay goes to the child; live signals go to its group.
    return delivery == KOVA_HOST_REPLAY ? -pid : pid;
}

static int32_t kova_host_claim(_Atomic uint64_t *slot, int sig, enum kova_host_delivery delivery) {
    uint64_t state = atomic_load(slot);
    const int32_t pid = kova_host_target(kova_host_slot_pid(state), sig, delivery);
    if (pid == 0) return 0;
    if (delivery != KOVA_HOST_LATER) {
        // Either the handler or registration forwards the first signal, not both.
        if (state & KOVA_HOST_FIRST) return 0;
        // Don't claim a group send before setsid creates the group.
        if (pid < 0 && kill(pid, 0) != 0 && errno == ESRCH) return 0;
        if (!atomic_compare_exchange_strong(slot, &state, state | KOVA_HOST_FIRST)) return 0;
    }
    return pid;
}

static void kova_host_on_signal(int sig) {
    const int saved = errno;
    uint32_t none = 0;
    const bool first = atomic_compare_exchange_strong(&kova_host_signalled, &none, (uint32_t)sig);
    for (size_t i = 0; i < KOVA_HOST_SLOTS; i++) {
        const int32_t pid = kova_host_claim(&kova_host_running[i], sig, first ? KOVA_HOST_FIRST_DELIVERY : KOVA_HOST_LATER);
        if (pid != 0) kill(pid, sig);
    }
    errno = saved;
}

void kova_host_scope_begin(void) {
    struct sigaction catch_it;
    memset(&catch_it, 0, sizeof catch_it);
    catch_it.sa_handler = kova_host_on_signal;
    catch_it.sa_flags = SA_RESTART;
    sigemptyset(&catch_it.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction before;
        kova_host_caught_held[i] = false;
        if (sigaction(kova_host_caught[i], NULL, &before) != 0 || before.sa_handler == SIG_IGN) continue;
        kova_host_caught_old[i] = before;
        kova_host_caught_held[i] = true;
        sigaction(kova_host_caught[i], &catch_it, NULL);
    }
}

int32_t kova_host_scope_end(void) {
    for (int i = 0; i < 4; i++)
        if (kova_host_caught_held[i]) sigaction(kova_host_caught[i], &kova_host_caught_old[i], NULL);
    const uint32_t sig = atomic_exchange(&kova_host_signalled, 0);
    return sig == KOVA_HOST_FORGOTTEN ? 0 : (int32_t)sig;
}

bool kova_host_interrupted(void) {
    const uint32_t sig = atomic_load(&kova_host_signalled);
    return sig != 0 && sig != KOVA_HOST_FORGOTTEN;
}

int32_t kova_host_track(int32_t pid, bool group) {
    const int32_t id = group ? -pid : pid;
    int32_t slot = -1;
    for (int32_t i = 0; i < KOVA_HOST_SLOTS && slot < 0; i++) {
        uint64_t empty = 0;
        if (atomic_compare_exchange_strong(&kova_host_running[i], &empty, (uint64_t)(uint32_t)id)) slot = i;
    }
    // Replays the first caught signal to the child if the handler hasn't claimed it; never INT
    // or QUIT to a child in this process's group.
    const uint32_t sig = atomic_load(&kova_host_signalled);
    if (sig != 0 && sig != KOVA_HOST_FORGOTTEN) {
        const int32_t to = slot >= 0 ? kova_host_claim(&kova_host_running[slot], (int)sig, KOVA_HOST_REPLAY)
                                     : kova_host_target(id, (int)sig, KOVA_HOST_REPLAY);
        if (to != 0) kill(to, (int)sig);
    }
    return slot;
}

void kova_host_untrack(int32_t slot) {
    if (slot >= 0 && slot < KOVA_HOST_SLOTS) atomic_store(&kova_host_running[slot], 0);
}

void kova_host_forget(void) {
    struct sigaction ignore;
    memset(&ignore, 0, sizeof ignore);
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    for (int i = 0; i < 4; i++) {
        struct sigaction now;
        if (sigaction(kova_host_caught[i], NULL, &now) == 0 && now.sa_handler == kova_host_on_signal)
            sigaction(kova_host_caught[i], &ignore, NULL);
    }
    atomic_store(&kova_host_signalled, KOVA_HOST_FORGOTTEN);
}

void kova_host_raise(int32_t sig) {
    raise(sig);
}

void kova_host_raise_default(int32_t sig) {
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(sig, &dfl, NULL);
    raise(sig);
}

// ---- the hosted helper's files ----

#include <sys/mman.h>

#ifdef __linux__
#define KOVA_HOST_IMAGE_SEALS (F_SEAL_WRITE | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL)
#define KOVA_HOST_REPORT_SEALS (F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL)
#endif

static volatile uint8_t *kova_host_report;

bool kova_host_report_valid(int32_t fd) {
#ifdef __linux__
    return fcntl(fd, F_GET_SEALS) == KOVA_HOST_REPORT_SEALS && lseek(fd, 0, SEEK_END) == 1;
#else
    return kova_host_image_size(fd) == KOVA_HOST_REPORT_SIZE;
#endif
}

bool kova_host_report_map(int32_t fd) {
    void *at = mmap(NULL, KOVA_HOST_REPORT_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (at == MAP_FAILED) return false;
    close(fd);
    kova_host_report = at;
    return true;
}

void kova_host_report_set(uint8_t byte) {
    if (kova_host_report != NULL) kova_host_report[0] = byte;
}

void kova_host_report_loaded(uint64_t base) {
#ifdef __APPLE__
    if (kova_host_report != NULL) *(volatile uint64_t *)(kova_host_report + 8) = base;
#else
    (void)base;
#endif
}

void kova_host_report_close(void) {
    if (kova_host_report == NULL) return;
    munmap((void *)kova_host_report, KOVA_HOST_REPORT_SIZE);
    kova_host_report = NULL;
}

int64_t kova_host_image_size(int32_t fd) {
#ifdef __linux__
    const int seals = fcntl(fd, F_GET_SEALS);
    if (seals < 0 || (seals & KOVA_HOST_IMAGE_SEALS) != KOVA_HOST_IMAGE_SEALS) return -1;
    const off_t size = lseek(fd, 0, SEEK_END);
    return size < 0 ? -1 : (int64_t)size;
#else
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) return -1;
    return (int64_t)st.st_size;
#endif
}

int64_t kova_host_read_at(int32_t fd, uint8_t *out, size_t out_len, uint64_t offset) {
    size_t done = 0;
    while (done < out_len) {
        const ssize_t n = pread(fd, out + done, out_len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (n == 0) break;
        done += (size_t)n;
    }
    return (int64_t)done;
}

int64_t kova_host_adopted(int32_t leader, int32_t *out, size_t out_len) {
#ifdef __linux__
    char path[64];
    snprintf(path, sizeof path, "/proc/self/task/%d/children", (int)getpid());
    FILE *f = fopen(path, "re");
    if (f == NULL) return -1;
    int64_t count = 0;
    long pid;
    while (fscanf(f, "%ld", &pid) == 1) {
        if (pid == leader) continue;
        if ((size_t)count < out_len) out[count] = (int32_t)pid;
        count++;
    }
    fclose(f);
    return count;
#else
    (void)leader;
    (void)out;
    (void)out_len;
    return 0;
#endif
}

// ---- process settings ----

#if defined(__linux__) && defined(__GLIBC__)
#include <malloc.h>
#endif

// By default glibc raises its mmap threshold each time a mapped block is freed, up to 32 MiB,
// and its trim threshold with it: a build's peak memory would then depend on the order it
// allocated in. Pinned, a block of 512 KiB or more is mapped on its own, and a heap gives back
// its top once 1 MiB of it is free.
void kova_host_pin_malloc(void) {
#if defined(__linux__) && defined(__GLIBC__)
    mallopt(M_MMAP_THRESHOLD, 512 * 1024);
    mallopt(M_TRIM_THRESHOLD, 1024 * 1024);
#endif
}

uint64_t kova_host_soft_limit(int32_t which, int32_t *err) {
    static const int resources[] = {RLIMIT_STACK, RLIMIT_AS, RLIMIT_DATA, RLIMIT_CPU, RLIMIT_FSIZE, RLIMIT_NOFILE, RLIMIT_NPROC};
    struct rlimit limit;
    *err = 0;
    if (which < 0 || which > 6) {
        *err = EINVAL;
        return 0;
    }
    if (getrlimit(resources[which], &limit) != 0) {
        *err = errno;
        return 0;
    }
    return (uint64_t)limit.rlim_cur;
}

int32_t kova_host_file_size_get(uint64_t *soft, uint64_t *hard) {
    struct rlimit limit;
    if (getrlimit(RLIMIT_FSIZE, &limit) != 0) return errno;
    *soft = (uint64_t)limit.rlim_cur;
    *hard = (uint64_t)limit.rlim_max;
    return 0;
}

int32_t kova_host_file_size_set(uint64_t soft, uint64_t hard) {
    const struct rlimit limit = {(rlim_t)soft, (rlim_t)hard};
    return setrlimit(RLIMIT_FSIZE, &limit) == 0 ? 0 : errno;
}

bool kova_host_ignore_xfsz(bool ignored) {
    struct sigaction action, before;
    memset(&action, 0, sizeof action);
    action.sa_handler = ignored ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGXFSZ, &action, &before) != 0) return false;
    return before.sa_handler == SIG_IGN;
}

// ---- files ----

int32_t kova_host_memory_file(const char *name) {
#ifdef __linux__
    const int fd = memfd_create(name, MFD_CLOEXEC);
    return fd < 0 ? -errno : fd;
#else
    (void)name;
    return -ENOSYS;
#endif
}

int32_t kova_host_write_at(int32_t fd, const uint8_t *data, size_t data_len, uint64_t offset) {
    size_t done = 0;
    while (done < data_len) {
        const ssize_t n = pwrite(fd, data + done, data_len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        done += (size_t)n;
    }
    return 0;
}

bool kova_host_executable(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return false;
    const bool ok = access(z, X_OK) == 0;
    free(z);
    return ok;
}

int32_t kova_host_machine(void) {
#if defined(__aarch64__)
    const int32_t arch = 1;
#else
    const int32_t arch = 0;
#endif
#ifdef __APPLE__
    return arch | 2;
#else
    return arch;
#endif
}

int32_t kova_host_open_dir(int32_t parent, const char *name) {
    const int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
    int fd = parent < 0 ? open(name, flags) : openat(parent, name, flags | O_NOFOLLOW);
    return fd < 0 ? -errno : fd;
}

int32_t kova_host_mkdir_at(int32_t dir, const char *name, uint32_t mode) {
    return mkdirat(dir, name, (mode_t)mode) == 0 ? 0 : errno;
}

int32_t kova_host_try_dir_lock(int32_t fd) {
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return 0;
    return errno == EWOULDBLOCK || errno == EINTR ? -1 : errno;
}

bool kova_host_same_file(int32_t fd, const char *path) {
    struct stat opened, named;
    return fstat(fd, &opened) == 0 && stat(path, &named) == 0 &&
           opened.st_dev == named.st_dev && opened.st_ino == named.st_ino;
}

bool kova_host_is_dir_at(int32_t fd, const char *name) {
    struct stat st;
    return fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(st.st_mode);
}

int32_t kova_host_transfer_at(int32_t from, const char *name, int32_t to, const char *target, bool link) {
    int rc = link ? linkat(from, name, to, target, 0) : renameat(from, name, to, target);
    return rc == 0 ? 0 : errno;
}

int32_t kova_host_unlink_at(int32_t fd, const char *name, bool dir) {
    return unlinkat(fd, name, dir ? AT_REMOVEDIR : 0) == 0 ? 0 : errno;
}

// Empty a private staging tree using only opened directories. Never descend into a link.
void kova_host_clear_dir(int32_t fd) {
    int scan = kova_host_open_dir(fd, ".");
    if (scan < 0) return;
    DIR *dir = fdopendir(scan);
    if (dir == NULL) {
        close(scan);
        return;
    }
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        const char *name = entry->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        if (unlinkat(fd, name, 0) == 0) continue;
        int child = kova_host_open_dir(fd, name);
        if (child < 0) continue;
        kova_host_clear_dir(child);
        close(child);
        unlinkat(fd, name, AT_REMOVEDIR);
    }
    closedir(dir);
}

int32_t kova_host_open_rewrite(int32_t dir, const char *source, const char *staged) {
    if (dir < 0) dir = AT_FDCWD;
    struct stat st;
    if (fstatat(dir, source, &st, AT_SYMLINK_NOFOLLOW) != 0) return -errno;
    if (S_ISLNK(st.st_mode)) return -ELOOP;
    const mode_t mode = st.st_mode & 07777;
    int fd;
    do fd = openat(dir, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) return -errno;
    if (fchmod(fd, mode) == 0) return fd;
    const int err = errno;
    close(fd);
    unlinkat(dir, staged, 0);
    return -err;
}

int32_t kova_host_sync_file(int32_t fd) {
    int result;
    do result = fsync(fd);
    while (result != 0 && errno == EINTR);
    return result == 0 ? 0 : errno;
}

int32_t kova_host_open_product(int32_t dir, const char *name, uint32_t *mode) {
    int fd;
    do fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    if (fd < 0) return -errno;
    struct stat st;
    const int err = fstat(fd, &st) < 0 ? errno : !S_ISREG(st.st_mode) ? EINVAL : 0;
    if (err == 0) {
        *mode = st.st_mode & 07777;
        return fd;
    }
    close(fd);
    return -err;
}

int32_t kova_host_create_product(int32_t dir, const char *name, uint32_t mode) {
    int fd;
    do fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
    while (fd < 0 && errno == EINTR);
    return fd < 0 ? -errno : fd;
}

int32_t kova_host_set_file_mode(int32_t fd, uint32_t mode) {
    return fchmod(fd, mode) == 0 ? 0 : errno;
}

int32_t kova_host_open_read(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return -ENOMEM;
    int fd;
    do fd = open(z, O_RDONLY | O_CLOEXEC);
    while (fd < 0 && errno == EINTR);
    const int err = errno;
    free(z);
    return fd < 0 ? -err : fd;
}

// Machine stamps are meaningful only within one boot. Sample the boot-relative
// clock too so a wall clock step can invalidate earlier observations.
bool kova_host_boot(uint8_t *id, size_t len, int64_t *times, size_t count) {
    if (len != 37 || count != 2) return false;
#ifdef __APPLE__
    if (sysctlbyname("kern.bootsessionuuid", id, &len, NULL, 0) != 0 || len != 37) return false;
    const clockid_t elapsed = CLOCK_MONOTONIC;
#else
    const int fd = open("/proc/sys/kernel/random/boot_id", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    const ssize_t n = read(fd, id, len);
    close(fd);
    if (n != 37) return false;
    const clockid_t elapsed = CLOCK_BOOTTIME;
#endif
    struct timespec wall, up;
    if (clock_gettime(CLOCK_REALTIME, &wall) || clock_gettime(elapsed, &up)) return false;
    times[0] = wall.tv_sec * 1000000000LL + wall.tv_nsec;
    times[1] = up.tv_sec * 1000000000LL + up.tv_nsec;
    return true;
}

static bool local_volume(const struct statfs *fs) {
#ifdef __APPLE__
    return (fs->f_flags & MNT_LOCAL) && !strcmp(fs->f_fstypename, "apfs");
#else
    return fs->f_type == BTRFS_SUPER_MAGIC || fs->f_type == EXT4_SUPER_MAGIC ||
           fs->f_type == XFS_SUPER_MAGIC || fs->f_type == TMPFS_MAGIC;
#endif
}

static bool local_file(int32_t fd) {
    struct statfs fs;
    return !fstatfs(fd, &fs) && local_volume(&fs);
}

// A path can switch volumes between lstat and statfs. Take both observations
// from one descriptor, without following a final link or reading file data.
static int local_stat(const char *path, struct stat *st) {
#ifdef __linux__
    const int access = O_PATH;
#else
    const int access = O_EVTONLY;
#endif
    const int fd = open(path, access | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return errno;
    int err = 0;
    if (fstat(fd, st) != 0) err = errno;
    else if (S_ISLNK(st->st_mode) || !local_file(fd)) err = ENOTSUP;
    close(fd);
    return err;
}

int32_t kova_host_stat(const uint8_t *path, size_t path_len, int32_t fd, int64_t *out, size_t out_len) {
    if (out_len < 7) return EINVAL;
    struct stat st;
    if (fd >= 0) {
        if (fstat(fd, &st) != 0) return errno;
    } else {
        if (memchr(path, 0, path_len) != NULL) return EINVAL;
        char *z = strndup((const char *)path, path_len);
        if (z == NULL) return ENOMEM;
        const int err = fd == -2 ? local_stat(z, &st) : (stat(z, &st) == 0 ? 0 : errno);
        free(z);
        if (err) return err;
    }
    int64_t kind = 10;
    switch (st.st_mode & S_IFMT) {
    case S_IFBLK: kind = 0; break;
    case S_IFCHR: kind = 1; break;
    case S_IFDIR: kind = 2; break;
    case S_IFIFO: kind = 3; break;
    case S_IFLNK: kind = 4; break;
    case S_IFREG: kind = 5; break;
    case S_IFSOCK: kind = 6; break;
#ifdef S_IFWHT
    case S_IFWHT: kind = 7; break;
#endif
    }
    if (out_len >= 8) out[7] = (int64_t)st.st_dev;
    out[0] = kind;
    out[1] = (int64_t)st.st_ino;
    out[2] = (int64_t)st.st_size;
#ifdef __APPLE__
    out[3] = (int64_t)st.st_mtimespec.tv_sec;
    out[4] = (int64_t)st.st_mtimespec.tv_nsec;
    out[5] = (int64_t)st.st_ctimespec.tv_sec;
    out[6] = (int64_t)st.st_ctimespec.tv_nsec;
#else
    out[3] = (int64_t)st.st_mtim.tv_sec;
    out[4] = (int64_t)st.st_mtim.tv_nsec;
    out[5] = (int64_t)st.st_ctim.tv_sec;
    out[6] = (int64_t)st.st_ctim.tv_nsec;
#endif
    return 0;
}

// The runtime owns the active fiber guard and the fault handler. Its private
// table in runtime/object.c belongs to this executable or library.
struct stack_hooks {
    int (*fiber_low)(uintptr_t);
    bool (*register_worker)(uintptr_t top, size_t reach);
    // Run before a panic's first line. A compiler may be built with an older runtime, whose
    // table ends before this (`panic_hook`).
    void (**panic_first)(void);
};
// A library binds only the table's start, so the end is weak there.
#ifdef __APPLE__
extern const struct stack_hooks stack_hooks __asm("section$start$__DATA_CONST$__kova_stack");
extern const char stack_hooks_end[] __asm("section$end$__DATA_CONST$__kova_stack");
#else
extern const struct stack_hooks stack_hooks __asm("__start_kova_stack");
extern const char stack_hooks_end[] __asm("__stop_kova_stack") __attribute__((weak));
#endif

static void (**panic_hook(void))(void) {
    const uintptr_t start = (uintptr_t)&stack_hooks, end = (uintptr_t)stack_hooks_end;
    return end >= start + sizeof stack_hooks ? stack_hooks.panic_first : NULL;
}

// ---- the compiler's own crash ----

// The faults a bug in the compiler ends it by, and `abort()`, which libc calls on a corrupt heap.
static const struct {
    int sig;
    const char *what;
} crashes[] = {
    {SIGSEGV, "Segmentation fault"}, {SIGBUS, "Bus error"}, {SIGILL, "Illegal instruction"},
    {SIGFPE, "Arithmetic exception"}, {SIGTRAP, "Trap"}, {SIGABRT, "Aborted"},
};
#define CRASHES (sizeof crashes / sizeof crashes[0])
static struct sigaction crash_before[CRASHES];
static char crash_line[512];
static size_t crash_line_len;
// 0, 1 while a thread writes the line, 2 once it has.
static _Atomic int crash_told;

static size_t crash_put(char *out, size_t at, size_t room, const char *text) {
    while (*text != 0 && at < room) out[at++] = *text++;
    return at;
}

// A release's files are mapped (`image/storage.kova`): one cut short while `kova` runs faults so.
static const char changed_install[] =
    "This is no bug if the files of this Kova install changed while it ran: put each version in a new directory.\n";

// Says once a process that it crashed and where to report it, then `what` happened, at `addr`
// where the processor raised it, and `hint`. In a signal handler: only async-signal-safe calls.
static void crash_tell(const char *what, const void *addr, const char *hint) {
    int none = 0;
    if (!atomic_compare_exchange_strong(&crash_told, &none, 1)) {
        // Another thread's crash must not end the process before the line is out. Bounded, as
        // the line may be stuck on a full pipe.
        for (int i = 0; i < 100 && atomic_load(&crash_told) == 1; i++) poll(NULL, 0, 10);
        return;
    }
    char out[sizeof crash_line + 64 + sizeof changed_install];
    memcpy(out, crash_line, crash_line_len);
    size_t at = crash_line_len;
    if (what != NULL) {
        at = crash_put(out, at, sizeof out, what);
        if (addr != NULL) {
            char hex[2 * sizeof(uintptr_t) + 1];
            char *digit = hex + sizeof hex - 1;
            *digit = 0;
            for (uintptr_t rest = (uintptr_t)addr; rest != 0; rest >>= 4) *--digit = "0123456789abcdef"[rest & 15];
            at = crash_put(out, at, sizeof out, " at address 0x");
            at = crash_put(out, at, sizeof out, digit);
        }
        at = crash_put(out, at, sizeof out, "\n");
        if (hint != NULL) at = crash_put(out, at, sizeof out, hint);
    }
    kova_host_write_stderr((const uint8_t *)out, at);
    atomic_store(&crash_told, 2);
}

static void crash_panic(void) {
    const int saved = errno;
    crash_tell(NULL, NULL, NULL);
    errno = saved;
}

// Whether the signal is known to be sent (`raise()` too), not a fault: it has no address then.
static bool crash_sent(int sig, const siginfo_t *info) {
#ifdef __APPLE__
    // `si_code` is never SI_USER here. A sent SIGTRAP or SIGABRT names its sender and a sent
    // SIGFPE has no code. The rest look like faults: a sent SIGILL where the thread was, a sent
    // SIGSEGV or SIGBUS at the last page the system gave the thread, or at none.
    return info->si_pid != 0 || (sig == SIGFPE && info->si_code == 0);
#else
    (void)sig;
    return info->si_code == SI_USER || info->si_code == SI_QUEUE || info->si_code == SI_TKILL;
#endif
}

// The process ends as it would have with no handler, by the same signal: raised here, and taken
// as the handler returns. The instruction is not left to run again and fault, as nothing would if
// the signal was sent. A bad access goes first to what handled it before, the runtime's handler,
// which makes a stack overflow a panic and returns from any other.
static void crash_caught(int sig, siginfo_t *info, void *context) {
    const int saved = errno;
    size_t i = 0;
    while (i < CRASHES - 1 && crashes[i].sig != sig) i++;
    const void *addr = crash_sent(sig, info) || sig == SIGABRT ? NULL : info->si_addr;
    // Another process that aborts this one, as a watchdog does, found no bug in it.
    if (sig != SIGABRT || info->si_pid == getpid())
        crash_tell(crashes[i].what, addr, sig == SIGBUS && addr != NULL ? changed_install : NULL);
    const struct sigaction *before = &crash_before[i];
    if ((sig == SIGSEGV || sig == SIGBUS) && addr != NULL && (before->sa_flags & SA_SIGINFO) != 0)
        before->sa_sigaction(sig, info, context);
    kova_host_raise_default(sig);
    errno = saved;
}

void kova_host_tell_crashes(const uint8_t *line, size_t line_len) {
    if (line_len > sizeof crash_line) line_len = sizeof crash_line;
    memcpy(crash_line, line, line_len);
    crash_line_len = line_len;
    void (**first)(void) = panic_hook();
    if (first != NULL) *first = crash_panic;
    struct sigaction caught;
    memset(&caught, 0, sizeof caught);
    caught.sa_sigaction = crash_caught;
    caught.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&caught.sa_mask);
    for (size_t i = 0; i < CRASHES; i++) sigaction(crashes[i].sig, &caught, &crash_before[i]);
}

#define FRESH_STACK_SIZE ((size_t)64 << 20)

struct stack_bounds {
    uintptr_t bottom, top;
};
static _Thread_local struct stack_bounds native_stack;

static bool stack_bounds(void) {
#ifdef __APPLE__
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
    size_t size = pthread_get_stacksize_np(pthread_self());
    if (!size || size >= top) return false;
    native_stack = (struct stack_bounds){top - size, top};
#else
    pthread_attr_t attr;
    if (pthread_getattr_np(pthread_self(), &attr) != 0) return false;
    void *addr;
    size_t size;
    int err = pthread_attr_getstack(&attr, &addr, &size);
    pthread_attr_destroy(&attr);
    if (err || !addr || !size || size > UINTPTR_MAX - (uintptr_t)addr) return false;
    native_stack = (struct stack_bounds){(uintptr_t)addr, (uintptr_t)addr + size};
#endif
    return true;
}

bool kova_host_stack_low(void) {
    uintptr_t at = (uintptr_t)__builtin_frame_address(0);
    int low = stack_hooks.fiber_low(at);
    if (low >= 0) return low;
    if (!native_stack.top && !stack_bounds()) return true;
    uintptr_t left = at - native_stack.bottom;
    size_t size = native_stack.top - native_stack.bottom;
    size_t reserve = size / 2;
    if (reserve > (8u << 20)) reserve = 8u << 20;
    return left >= size || left < reserve;
}

struct stack_call {
    kova_host_resume resume;
    void *state;
    const void *options;
    void *result;
    size_t guard;
    int error;
};

static void *run_on_stack(void *arg) {
    struct stack_call *call = arg;
    if (!stack_bounds() || !stack_hooks.register_worker(native_stack.top,
            native_stack.top - native_stack.bottom + call->guard)) {
        call->error = ENOMEM;
    } else {
        call->resume(call->state, call->options, call->result);
    }
    return call;
}

int32_t kova_host_fresh_stack(kova_host_resume resume, void *state, const void *options, void *result) {
    long page = sysconf(_SC_PAGESIZE);
    if (page <= 0) return EINVAL;
    struct stack_call call = {resume, state, options, result, (size_t)page, 0};
    pthread_attr_t attr;
    int err = pthread_attr_init(&attr);
    if (err) return err;
    pthread_t thread;
    err = pthread_attr_setstacksize(&attr, FRESH_STACK_SIZE);
    if (!err) err = pthread_attr_setguardsize(&attr, call.guard);
    // pthread_join is a cancellation point. Keep the borrowed frames alive even
    // if the caller is cancelled, and never accept a partially written result.
    int prior;
    if (!err) err = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &prior);
    if (err) {
        pthread_attr_destroy(&attr);
        return err;
    }
    err = pthread_create(&thread, &attr, run_on_stack, &call);
    pthread_attr_destroy(&attr);
    if (!err) {
        void *done;
        if (pthread_join(thread, &done) != 0 || done != &call) abort();
        err = call.error;
    }
    if (pthread_setcancelstate(prior, NULL) != 0) abort();
    return err;
}

struct written_borrows {
    kova_written_resume resume;
    void *reader, *names, *store, *diags;
};

static void resume_written(void *state, const void *source, void *call) {
    struct written_borrows *b = state;
    b->resume(b->reader, source, b->names, b->store, b->diags, call);
}

int32_t kova_host_fresh_written(kova_written_resume resume, void *reader, const void *source,
                                void *names, void *store, void *diags, void *call) {
    struct written_borrows b = {resume, reader, names, store, diags};
    return kova_host_fresh_stack(resume_written, &b, source, call);
}

struct walk_borrows {
    kova_walk_resume resume;
    void *state, *input;
    const void *arena;
};

static void resume_walk(void *state, const void *source, void *call) {
    struct walk_borrows *b = state;
    b->resume(b->state, source, b->arena, b->input, call);
}

int32_t kova_host_fresh_walk(kova_walk_resume resume, void *state, const void *source,
                                const void *arena, void *input, void *call) {
    struct walk_borrows b = {resume, state, input, arena};
    return kova_host_fresh_stack(resume_walk, &b, source, call);
}
