// Linux syscall observation. Cache policy and replay live above this shim.
#define _GNU_SOURCE
#include "host.h"

#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/audit.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

// The kernel's stable PTRACE_GET_SYSCALL_INFO layout (also on libc versions
// without a declaration of the buffer).
struct syscall_info {
    uint8_t op;
    uint32_t arch;
    uint64_t ip, sp;
    union {
        struct { uint64_t nr, args[6]; } enter;
        struct { int64_t result; uint8_t error; } leave;
    } data;
};

#ifndef PTRACE_GET_SYSCALL_INFO
#define PTRACE_GET_SYSCALL_INFO 0x420e
#endif

#ifdef __x86_64__
#define TRACE_ARCH AUDIT_ARCH_X86_64
#else
#define TRACE_ARCH AUDIT_ARCH_AARCH64
#endif

#define PATH_ROOM (2 * PATH_MAX)
#define TRACE_BUDGET (8u * 1024 * 1024)
#define TRACE_THREADS 256
#define VIRTUAL_CWD "/proc/self/cwd"

// Shared with the Kova reader, not an on-disk format.
enum { PRESENT = 1, LISTING = 2, FIXED = 4, WRITE = 8 };
enum lookup { OPEN, PROBE };
struct event {
    char *path;
    int64_t words[8];
};
struct pending {
    pid_t pid;
    // Its initial stop arrived before the parent's fork event.
    bool parked;
    enum lookup how;
    int64_t flags;
    char *path;
};
struct trace {
    pthread_t thread;
    pid_t root;
    bool complete;
    size_t count, room, bytes;
    struct event *events;
    struct pending tasks[TRACE_THREADS];
};

static bool prefix(const char *text, const char *start) {
    return strncmp(text, start, strlen(start)) == 0;
}

static bool virtual_path(const char *path) {
    return prefix(path, VIRTUAL_CWD) && (path[sizeof VIRTUAL_CWD - 1] == '/' || path[sizeof VIRTUAL_CWD - 1] == 0);
}

static bool proc_link(pid_t pid, const char *field, char *out) {
    char link[80];
    snprintf(link, sizeof link, "/proc/%d/%s", pid, field);
    ssize_t len = readlink(link, out, PATH_MAX);
    if (len < 1 || len == PATH_MAX || out[0] != '/') return false;
    out[len] = 0;
    return true;
}

static bool append_event(struct trace *t, const char *path, int64_t flags, const char *stat_path) {
    size_t len = strlen(path);
    size_t charge = len + 1 + sizeof(struct event);
    if (charge > TRACE_BUDGET - t->bytes) return false;
    struct event event = {0};
    event.words[0] = flags;
    if (stat_path != NULL) {
        if (kova_host_stat((const uint8_t *)stat_path, strlen(stat_path), -1, event.words + 1, 7) != 0) return false;
        int64_t kind = event.words[1];
        if (flags & LISTING) {
            if (kind != 2) return false;
        } else if (kind != 2 && kind != 5 && strcmp(path, "/dev/null") != 0) {
            return false;
        }
        // A search directory's identity matters, but a listing needs its times too.
        if (kind == 2 && !(flags & LISTING)) memset(event.words + 3, 0, 5 * sizeof(int64_t));
    }
    if (t->room == t->count) {
        size_t room = t->room ? t->room * 2 : 64;
        struct event *events = realloc(t->events, room * sizeof(*events));
        if (events == NULL) return false;
        t->events = events;
        t->room = room;
    }
    event.path = strdup(path);
    if (event.path == NULL) return false;
    t->bytes += charge;
    t->events[t->count++] = event;
    return true;
}

static struct pending *slot(struct trace *t, pid_t pid, bool add) {
    struct pending *free_slot = NULL;
    for (size_t i = 0; i < TRACE_THREADS; i++) {
        struct pending *p = t->tasks + i;
        if (p->pid == pid) return p;
        if (p->pid == 0 && free_slot == NULL) free_slot = p;
    }
    if (!add || free_slot == NULL) return NULL;
    free_slot->pid = pid;
    return free_slot;
}

// Calls that need no new pathname observation. Default is to decline caching:
// an unknown ABI or syscall cannot silently add an untracked input.
static bool no_lookup(uint64_t nr) {
    switch (nr) {
    case SYS_read: case SYS_write: case SYS_readv: case SYS_writev:
    case SYS_pread64: case SYS_pwrite64: case SYS_close: case SYS_lseek:
    case SYS_fstat: case SYS_fcntl: case SYS_ioctl: case SYS_ftruncate:
    case SYS_brk: case SYS_mmap: case SYS_mprotect: case SYS_munmap: case SYS_mremap: case SYS_madvise:
    case SYS_rt_sigaction: case SYS_rt_sigprocmask: case SYS_rt_sigreturn: case SYS_sigaltstack:
    case SYS_getpid: case SYS_gettid: case SYS_getppid: case SYS_getuid: case SYS_geteuid:
    case SYS_getgid: case SYS_getegid: case SYS_clock_gettime: case SYS_gettimeofday: case SYS_getrandom:
    case SYS_set_tid_address: case SYS_set_robust_list: case SYS_futex: case SYS_prlimit64:
    case SYS_sched_getaffinity: case SYS_sched_yield: case SYS_nanosleep: case SYS_clock_nanosleep:
    case SYS_clone: case SYS_wait4: case SYS_waitid: case SYS_exit: case SYS_exit_group:
    case SYS_pipe2: case SYS_dup: case SYS_dup3: case SYS_ppoll:
    case SYS_kill: case SYS_tgkill: case SYS_getrusage: case SYS_uname: case SYS_sysinfo:
    case SYS_getcwd: case SYS_chdir: case SYS_fchdir:
    // The driver resolves its own install path.
    case SYS_readlinkat:
#ifdef SYS_rseq
    case SYS_rseq:
#endif
#ifdef SYS_clone3
    case SYS_clone3:
#endif
#ifdef SYS_close_range
    case SYS_close_range:
#endif
#ifdef __x86_64__
    case SYS_poll: case SYS_arch_prctl: case SYS_vfork: case SYS_fork: case SYS_pipe: case SYS_dup2:
    case SYS_readlink: case SYS_lstat: case SYS_getrlimit:
#endif
        return true;
    default:
        return false;
    }
}

static bool read_path(pid_t pid, uint64_t addr, int fd, char *path, int64_t *fixed) {
    char name[PATH_MAX], field[40];
    struct iovec here = {name, sizeof name}, there = {(void *)(uintptr_t)addr, sizeof name};
    ssize_t n = process_vm_readv(pid, &here, 1, &there, 1, 0);
    if (n < 1 || memchr(name, 0, (size_t)n) == NULL) return false;
    if (name[0] == 0 || strcmp(name, "/proc/self/fd") == 0) {
        path[0] = 0;
        return true;
    }
    *fixed = 0;
    if (strcmp(name, "/proc/self/exe") == 0) {
        if (!proc_link(pid, "exe", path)) return false;
        *fixed = FIXED;
    } else if (virtual_path(name)) {
        if (!proc_link(pid, "cwd", path)) return false;
        strcat(path, name + sizeof VIRTUAL_CWD - 1);
    } else if (prefix(name, "/proc/")) {
        return false;
    } else if (name[0] == '/') {
        strcpy(path, name);
        *fixed = FIXED;
    } else {
        if (fd == AT_FDCWD) strcpy(field, "cwd");
        else snprintf(field, sizeof field, "fd/%d", fd);
        if (!proc_link(pid, field, path)) return false;
        // Do not collapse `..` across a symbolic link.
        strcat(path, "/");
        strcat(path, name);
    }
    return true;
}

static bool write_attempt(struct trace *t, pid_t pid, uint64_t addr, int fd) {
    char path[PATH_ROOM];
    int64_t fixed;
    return read_path(pid, addr, fd, path, &fixed) && path[0] && append_event(t, path, WRITE, NULL);
}

static bool enter(struct trace *t, struct pending *p, const struct syscall_info *s) {
    uint64_t nr = s->data.enter.nr;
    const uint64_t *a = s->data.enter.args;
    enum lookup how;
    bool at = false;
    uint64_t open_flags = 0;
    char path[PATH_ROOM];
    char field[40];
    switch (nr) {
    case SYS_getdents64:
#ifdef __x86_64__
    case SYS_getdents:
#endif
        snprintf(field, sizeof field, "fd/%d", (int)a[0]);
        if (!proc_link(p->pid, field, path)) return false;
        snprintf(field, sizeof field, "/proc/%d/fd", p->pid);
        if (strcmp(path, field) == 0) return true;
        return !prefix(path, "/proc/") && append_event(t, path, PRESENT | LISTING, path);
    case SYS_unlinkat:
        return write_attempt(t, p->pid, a[1], (int)a[0]);
#ifdef SYS_renameat
    case SYS_renameat:
#endif
#ifdef SYS_renameat2
    case SYS_renameat2:
#endif
        return write_attempt(t, p->pid, a[1], (int)a[0]) && write_attempt(t, p->pid, a[3], (int)a[2]);
    case SYS_openat: how = OPEN; at = true; open_flags = a[2]; break;
    case SYS_newfstatat: case SYS_faccessat: case SYS_statx:
#ifdef SYS_faccessat2
    case SYS_faccessat2:
#endif
        how = PROBE; at = true; break;
    case SYS_execve: how = PROBE; break;
#ifdef __x86_64__
    case SYS_open: how = OPEN; open_flags = a[1]; break;
    case SYS_creat: case SYS_unlink:
        return write_attempt(t, p->pid, a[0], AT_FDCWD);
    case SYS_rename:
        return write_attempt(t, p->pid, a[0], AT_FDCWD) && write_attempt(t, p->pid, a[1], AT_FDCWD);
    case SYS_stat: case SYS_access: how = PROBE; break;
#endif
    default: return no_lookup(nr);
    }
    int64_t fixed;
    if (!read_path(p->pid, a[at], at ? (int)a[0] : AT_FDCWD, path, &fixed)) return false;
    // Record attempts even on failure: a compiler may depend on whether it could write.
    if (how == OPEN && (open_flags & (O_ACCMODE | O_CREAT | O_TRUNC | (O_TMPFILE & ~O_DIRECTORY))))
        return path[0] && append_event(t, path, WRITE, NULL);
    if (!path[0]) return true;
    p->path = strdup(path);
    if (p->path == NULL) return false;
    p->how = how;
    p->flags = fixed;
    return true;
}

static bool syscall_stop(struct trace *t, pid_t pid) {
    struct syscall_info s = {0};
    if (ptrace(PTRACE_GET_SYSCALL_INFO, pid, sizeof s, &s) < 0 || s.arch != TRACE_ARCH) return false;
    struct pending *p = slot(t, pid, false);
    if (p == NULL) return false;
    if (s.op == 1) {
        free(p->path);
        p->path = NULL;
        return enter(t, p, &s);
    }
    if (s.op != 2) return false;
    if (p->path == NULL) return true;
    const int64_t result = s.data.leave.result;
    bool ok;
    if (result >= 0) {
        char fd[80];
        snprintf(fd, sizeof fd, "/proc/%d/fd/%lld", pid, (long long)result);
        ok = append_event(t, p->path, p->flags | PRESENT, p->how == OPEN ? fd : p->path);
    } else {
        ok = result == -ENOENT && append_event(t, p->path, p->flags, NULL);
    }
    free(p->path);
    p->path = NULL;
    return ok;
}

static void forget_task(struct trace *t, pid_t pid) {
    for (size_t i = 0; i < TRACE_THREADS; i++) {
        struct pending *p = t->tasks + i;
        if (p->pid != pid) continue;
        free(p->path);
        *p = (struct pending){0};
        return;
    }
}

static void *observe(void *opaque) {
    struct trace *t = opaque;
    siginfo_t stop;
    int rc;
    do rc = waitid(P_PID, (id_t)t->root, &stop, WSTOPPED | WEXITED | WNOWAIT);
    while (rc != 0 && errno == EINTR);
    if (rc != 0 || stop.si_code != CLD_STOPPED) return NULL;
    const unsigned opts = PTRACE_O_TRACESYSGOOD | PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK |
                          PTRACE_O_TRACECLONE | PTRACE_O_TRACEEXEC | PTRACE_O_TRACEEXIT | PTRACE_O_EXITKILL;
    if (ptrace(PTRACE_SEIZE, t->root, 0, opts) < 0) {
        kill(t->root, SIGCONT);
        return NULL;
    }
    kill(t->root, SIGCONT);
    bool valid = true, execed = false, detaching = false;
    slot(t, t->root, true);
    for (;;) {
        int status;
        // Only our tracees, not an unrelated child waited on by another build.
        pid_t pid = waitpid(-1, &status, __WNOTHREAD | __WALL);
        if (pid < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (!WIFSTOPPED(status)) {
            if (pid == t->root) valid = false;
            forget_task(t, pid);
            continue;
        }
        unsigned event = (unsigned)status >> 16;
        int sig = WSTOPSIG(status);
        bool syscall = sig == (SIGTRAP | 0x80);
        int deliver = event || syscall ? 0 : sig;
        bool driver_exit = pid == t->root && event == PTRACE_EVENT_EXIT;
        bool forked = event == PTRACE_EVENT_FORK || event == PTRACE_EVENT_VFORK || event == PTRACE_EVENT_CLONE;
        unsigned long related;
        bool lost = false;
        if (forked && !detaching) {
            // The new task is already attached, even if we never saw a syscall stop from it.
            struct pending *child = ptrace(PTRACE_GETEVENTMSG, pid, 0, &related) < 0
                ? NULL : slot(t, (pid_t)related, true);
            lost = child == NULL;
            if (child != NULL && child->parked) {
                child->parked = false;
                if (ptrace(PTRACE_SYSCALL, child->pid, 0, 0) < 0) valid = false;
            }
        } else if (event == PTRACE_EVENT_STOP && !detaching && slot(t, pid, false) == NULL) {
            // Keep it stopped until we have paired it with its parent's event, so it cannot
            // exit before we register it at that event.
            struct pending *child = slot(t, pid, true);
            if (child != NULL) {
                child->parked = true;
                continue;
            }
            lost = true;
        } else if (event == PTRACE_EVENT_EXEC && !detaching) {
            lost = ptrace(PTRACE_GETEVENTMSG, pid, 0, &related) < 0;
            if (!lost && (pid_t)related != pid) {
                forget_task(t, (pid_t)related);
                lost = slot(t, pid, true) == NULL;
            }
            if (pid == t->root) execed = true;
        }
        if (!detaching && (driver_exit || lost)) {
            // Interrupt running tracees for detach. A fork racing the interrupts also
            // queues its child's initial stop; detach it when that stop is collected.
            for (size_t i = 0; i < TRACE_THREADS; i++) {
                struct pending *p = t->tasks + i;
                if (p->pid == 0 || p->pid == pid) continue;
                valid = false;
                if (p->parked && ptrace(PTRACE_DETACH, p->pid, 0, 0) == 0) forget_task(t, p->pid);
                else ptrace(PTRACE_INTERRUPT, p->pid, 0, 0);
            }
            detaching = true;
        }
        if (detaching) {
            if (ptrace(PTRACE_DETACH, pid, 0, deliver) == 0) {
                forget_task(t, pid);
                if (driver_exit) t->complete = valid && !lost && execed;
                continue;
            }
            valid = false;
        }
        if (syscall && execed && valid) valid = syscall_stop(t, pid);
        if (ptrace(PTRACE_SYSCALL, pid, 0, deliver) < 0) valid = false;
    }
    return NULL;
}

bool kova_host_trace_supported(void) { return true; }

void *kova_host_trace_start(int32_t pid) {
    struct trace *t = calloc(1, sizeof *t);
    if (t == NULL) return NULL;
    t->root = pid;
    if (pthread_create(&t->thread, NULL, observe, t) != 0) {
        free(t);
        return NULL;
    }
    return t;
}

size_t kova_host_trace_join(void *trace) {
    struct trace *t = trace;
    pthread_join(t->thread, NULL);
    return t->complete ? t->count : 0;
}

size_t kova_host_trace_event(const void *trace, size_t at, uint8_t *path, size_t room, int64_t *words, size_t count) {
    const struct trace *t = trace;
    if (at >= t->count || count != 8) return 0;
    const struct event *e = t->events + at;
    size_t len = strlen(e->path);
    if (len > room) return 0;
    memcpy(path, e->path, len);
    memcpy(words, e->words, sizeof e->words);
    return len;
}

void kova_host_trace_free(void *trace) {
    struct trace *t = trace;
    for (size_t i = 0; i < t->count; i++) free(t->events[i].path);
    for (size_t i = 0; i < TRACE_THREADS; i++) free(t->tasks[i].path);
    free(t->events);
    free(t);
}
#else
bool kova_host_trace_supported(void) { return false; }
void *kova_host_trace_start(int32_t pid) { (void)pid; return 0; }
size_t kova_host_trace_join(void *trace) { (void)trace; return 0; }
size_t kova_host_trace_event(const void *trace, size_t at, uint8_t *path, size_t room, int64_t *words, size_t count) {
    (void)trace; (void)at; (void)path; (void)room; (void)words; (void)count;
    return 0;
}
void kova_host_trace_free(void *trace) { (void)trace; }
#endif
