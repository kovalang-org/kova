// Linux syscall observation. Cache policy and replay live above this shim.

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
enum lookup { OPEN, PROBE, EXECUTE };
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
    sem_t ready;
    atomic_bool armed;
    pid_t root;
    int32_t mode;
    bool filter_driver, filtered, complete, ran_linker, retry;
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
        if (kovac_host_stat((const uint8_t *)stat_path, strlen(stat_path), -1, event.words + 1, 7) != 0) return false;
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
static const int no_lookup[] = {
    SYS_read, SYS_write, SYS_readv, SYS_writev,
    SYS_pread64, SYS_pwrite64, SYS_close, SYS_lseek,
    SYS_fstat, SYS_fcntl, SYS_ioctl, SYS_ftruncate,
    SYS_brk, SYS_mmap, SYS_mprotect, SYS_munmap, SYS_mremap, SYS_madvise,
    SYS_rt_sigaction, SYS_rt_sigprocmask, SYS_rt_sigreturn, SYS_sigaltstack,
    SYS_getpid, SYS_gettid, SYS_getppid, SYS_getuid, SYS_geteuid,
    SYS_getgid, SYS_getegid, SYS_clock_gettime, SYS_gettimeofday, SYS_getrandom,
    SYS_set_tid_address, SYS_set_robust_list, SYS_futex, SYS_prlimit64,
    SYS_sched_getaffinity, SYS_sched_yield, SYS_nanosleep, SYS_clock_nanosleep,
    SYS_clone, SYS_wait4, SYS_waitid, SYS_exit, SYS_exit_group,
    SYS_pipe2, SYS_dup, SYS_dup3, SYS_ppoll,
    SYS_kill, SYS_tgkill, SYS_getrusage, SYS_uname, SYS_sysinfo,
    SYS_getcwd, SYS_chdir, SYS_fchdir, SYS_umask,
    // The driver resolves its own install path.
    SYS_readlinkat,
#ifdef SYS_rseq
    SYS_rseq,
#endif
#ifdef SYS_clone3
    SYS_clone3,
#endif
#ifdef SYS_close_range
    SYS_close_range,
#endif
#ifdef __x86_64__
    SYS_poll, SYS_arch_prctl, SYS_vfork, SYS_fork, SYS_pipe, SYS_dup2,
    SYS_readlink, SYS_lstat, SYS_getrlimit,
#endif
};
#define SKIP_COUNT (sizeof no_lookup / sizeof no_lookup[0])

static void install_filter(void) {
    struct sock_filter code[SKIP_COUNT + 5] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, TRACE_ARCH, 0, SKIP_COUNT + 1),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        [3 + SKIP_COUNT] = BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_TRACE),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    _Static_assert(SKIP_COUNT + 1 <= UINT8_MAX, "seccomp jump too long");
    for (size_t i = 0; i < SKIP_COUNT; i++)
        code[3 + i] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, no_lookup[i], SKIP_COUNT - i, 0);
    struct sock_fprog prog = {sizeof code / sizeof code[0], code};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0)
        prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0, 0);
}

// The launching thread sleeps in clone until exec or exit. Its observer
// must therefore already be running when the child stops before exec.
int32_t kovac_host_trace_stop(void *trace) {
    struct trace *t = trace;
    t->root = getpid();
    sem_post(&t->ready);
    if (kill(t->root, SIGSTOP) != 0) return errno;
    // RET_TRACE without a tracer would make the tool's lookups fail.
    if (atomic_load(&t->armed)) install_filter();
    return 0;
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
    // GNU ld ends by making its output executable.
    case SYS_fchmodat:
#ifdef SYS_fchmodat2
    case SYS_fchmodat2:
#endif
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
    case SYS_execve: how = EXECUTE; break;
#ifdef __x86_64__
    case SYS_open: how = OPEN; open_flags = a[1]; break;
    case SYS_creat: case SYS_unlink: case SYS_chmod:
        return write_attempt(t, p->pid, a[0], AT_FDCWD);
    case SYS_rename:
        return write_attempt(t, p->pid, a[0], AT_FDCWD) && write_attempt(t, p->pid, a[1], AT_FDCWD);
    case SYS_stat: case SYS_access: how = PROBE; break;
#endif
    default:
        for (size_t i = 0; i < SKIP_COUNT; i++)
            if (nr == (uint64_t)no_lookup[i]) return true;
        return false;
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

static bool syscall_stop(struct trace *t, pid_t pid, bool seccomp) {
    struct syscall_info s = {0};
    if (ptrace(PTRACE_GET_SYSCALL_INFO, pid, sizeof s, &s) < 0 || s.arch != TRACE_ARCH) return false;
    struct pending *p = slot(t, pid, false);
    if (p == NULL) return false;
    // The seccomp record (op 3) starts with the same nr and args as entry.
    if (seccomp || s.op == 1) {
        if (s.op != (seccomp ? 3 : 1) || p->path != NULL) return false;
        return enter(t, p, &s);
    }
    if (s.op != 2) return false;
    if (p->path == NULL) return true;
    const int64_t result = s.data.leave.result;
    bool ok;
    if (result >= 0) {
        char actual[80];
        if (p->how == EXECUTE) {
            snprintf(actual, sizeof actual, "/proc/%d/exe", pid);
        } else if (p->how == OPEN) {
            snprintf(actual, sizeof actual, "/proc/%d/fd/%lld", pid, (long long)result);
        }
        ok = append_event(t, p->path, p->flags | PRESENT, p->how == PROBE ? p->path : actual);
    } else {
        ok = result == -ENOENT && append_event(t, p->path, p->flags, NULL);
    }
    free(p->path);
    p->path = NULL;
    return ok;
}

// A thread killed by exit_group may never report a lookup's result.
static bool forget_task(struct trace *t, pid_t pid) {
    struct pending *p = slot(t, pid, false);
    if (!p) return false;
    bool complete = p->path == NULL;
    free(p->path);
    *p = (struct pending){0};
    return complete;
}

// Wait for a tracee of this thread, but leave the root's exit for the launcher:
// both are in one process, so reaping it here would lose the tool's status.
// A task can die in a stop, so collect only the kind of change seen. Its
// pid is negative once dead, or 0 with nothing left to wait for.
static pid_t next_change(struct trace *t, int changes, int *status) {
    for (;;) {
        siginfo_t info = {0};
        if (waitid(P_ALL, 0, &info, changes | WNOWAIT | __WNOTHREAD | __WALL) != 0) {
            if (errno == EINTR) continue;
            return 0;
        }
        pid_t pid = info.si_pid;
        bool stopped = info.si_code == CLD_TRAPPED || info.si_code == CLD_STOPPED;
        if (!stopped && pid == t->root) return -pid;
        info = (siginfo_t){0};
        int rc = waitid(P_PID, (id_t)pid, &info, (stopped ? WSTOPPED : WEXITED) | WNOHANG | __WNOTHREAD | __WALL);
        if (rc != 0 || info.si_pid == 0) continue;
        *status = info.si_status;
        return stopped ? pid : -pid;
    }
}

// Interrupt running tracees for detach. A fork racing the interrupts also
// queues its child's initial stop; detach it when that stop is collected.
// Returns whether there were any.
static bool release_others(struct trace *t, pid_t pid) {
    bool any = false;
    for (size_t i = 0; i < TRACE_THREADS; i++) {
        struct pending *p = t->tasks + i;
        if (p->pid == 0 || p->pid == pid) continue;
        any = true;
        // A filtered descendant still needs a tracer until it exits.
        if (t->filtered) {
            if (p->parked) ptrace(PTRACE_CONT, p->pid, 0, 0);
            continue;
        }
        if (p->parked && ptrace(PTRACE_DETACH, p->pid, 0, 0) == 0) forget_task(t, p->pid);
        else ptrace(PTRACE_INTERRUPT, p->pid, 0, 0);
    }
    return any;
}

// Both ptrace and no_new_privs can suppress a tool's credential change.
static bool ordinary_exec(pid_t pid) {
    char path[80];
    struct stat st;
    snprintf(path, sizeof path, "/proc/%d/exe", pid);
    return stat(path, &st) == 0 && !(st.st_mode & (S_ISUID | S_ISGID));
}

// At the exec stop the kernel has resolved links and script interpreters, but
// no wrapper has run yet. A wrapper can itself check whether it is traced.
static bool link_helper(struct trace *t, pid_t pid) {
    char exe[PATH_MAX];
    if (t->ran_linker || !proc_link(pid, "exe", exe)) return false;
    if ((prefix(exe, "/usr/libexec/gcc/") || prefix(exe, "/usr/lib/gcc/")) &&
        !strcmp(strrchr(exe, '/'), "/collect2")) return true;
    bool bfd = !strcmp(exe, "/usr/bin/ld.bfd") || !strcmp(exe, "/usr/bin/x86_64-linux-gnu-ld.bfd") ||
               !strcmp(exe, "/usr/bin/aarch64-linux-gnu-ld.bfd");
    if (bfd) {
        if (t->mode == KOVAC_TRACE_LLD) return false;
    } else if (strcmp(exe, "/usr/bin/lld") != 0) {
        const char *llvm = "/usr/lib/llvm-";
        if (!prefix(exe, llvm)) return false;
        const char *version = exe + strlen(llvm);
        size_t n = strspn(version, "0123456789");
        if (!n || strcmp(version + n, "/bin/lld") != 0) return false;
    }
    t->ran_linker = true;
    return true;
}

static void *observe(void *opaque) {
    struct trace *t = opaque;
    int rc;
    do rc = sem_wait(&t->ready); while (rc != 0 && errno == EINTR);
    if (rc != 0 || !t->root) return NULL;
    siginfo_t stop;
    do rc = waitid(P_PID, (id_t)t->root, &stop, WSTOPPED | WEXITED | WNOWAIT);
    while (rc != 0 && errno == EINTR);
    if (rc != 0 || stop.si_code != CLD_STOPPED) return NULL;
    const unsigned opts = PTRACE_O_TRACESYSGOOD | PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK |
                          PTRACE_O_TRACECLONE | PTRACE_O_TRACEEXEC | PTRACE_O_TRACEEXIT |
                          PTRACE_O_EXITKILL | (t->filter_driver ? PTRACE_O_TRACESECCOMP : 0);
    bool direct = t->mode == KOVAC_TRACE_DIRECT;
    bool linking = direct || t->mode == KOVAC_TRACE_LINK || t->mode == KOVAC_TRACE_LLD;
    if (ptrace(PTRACE_SEIZE, t->root, 0, opts) < 0) {
        t->retry = linking;
        kill(t->root, linking ? SIGKILL : SIGCONT);
        return NULL;
    }
    atomic_store(&t->armed, t->filter_driver);
    kill(t->root, SIGCONT);
    bool valid = true, execed = false, detaching = false;
    int changes = WSTOPPED | WEXITED;
    slot(t, t->root, true);
    for (;;) {
        int status;
        // Only our tracees, not an unrelated child waited on by another build.
        pid_t pid = next_change(t, changes, &status);
        if (pid == 0) break;
        if (pid == -t->root) {
            // Killed before we could detach it at its exit stop. Its helpers are of
            // no use without it, and filtered ones cannot run on without a tracer:
            // returning kills them (PTRACE_O_EXITKILL).
            valid = false;
            if (t->filtered) break;
            // Its exit stays pending, so wait only for the others' stops now.
            changes = WSTOPPED;
            if (!detaching) release_others(t, t->root);
            detaching = true;
            continue;
        }
        if (pid < 0) {
            if (!forget_task(t, -pid)) valid = false;
            continue;
        }
        unsigned event = (unsigned)status >> 8;
        int sig = status & 0xff;
        bool syscall = sig == (SIGTRAP | 0x80);
        int deliver = event || syscall ? 0 : sig;
        bool driver_exit = pid == t->root && event == PTRACE_EVENT_EXIT;
        bool forked = event == PTRACE_EVENT_FORK || event == PTRACE_EVENT_VFORK || event == PTRACE_EVENT_CLONE;
        unsigned long related;
        bool lost = false;
        bool seccomp = event == PTRACE_EVENT_SECCOMP;
        // Only switch on proof that the launcher installed the filter: its
        // own execve hits the filter before the driver's first instruction.
        if (seccomp && !execed && pid == t->root) t->filtered = true;
        if (forked && !detaching) {
            // The new task is already attached, even if we never saw a syscall stop from it.
            struct pending *child = ptrace(PTRACE_GETEVENTMSG, pid, 0, &related) < 0
                ? NULL : slot(t, (pid_t)related, true);
            lost = child == NULL;
            if (child != NULL && child->parked) {
                child->parked = false;
                if (ptrace(t->filtered ? PTRACE_CONT : PTRACE_SYSCALL, child->pid, 0, 0) < 0) valid = false;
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
        } else if (event == PTRACE_EVENT_EXEC && (!detaching || t->filtered)) {
            lost = ptrace(PTRACE_GETEVENTMSG, pid, 0, &related) < 0;
            if (!lost && (pid_t)related != pid) {
                // A non-leader exec changes pid and loses its pending lookup.
                valid = false;
                forget_task(t, (pid_t)related);
                lost = slot(t, pid, true) == NULL;
            }
            if (linking && (!ordinary_exec(pid) || ((direct || execed) && !link_helper(t, pid)))) {
                // Detach cannot undo a credential decision, RET_TRACE or the
                // private TMPDIR. Let the driver reap the helper, then retry.
                t->retry = true;
                kill(pid, SIGKILL);
                lost = true;
            }
            if (pid == t->root) execed = true;
        }
        if (!detaching && (driver_exit || lost)) {
            if (release_others(t, pid)) valid = false;
            detaching = true;
        }
        if (detaching && (driver_exit || !t->filtered)) {
            if (ptrace(PTRACE_DETACH, pid, 0, deliver) == 0) {
                if (!forget_task(t, pid)) valid = false;
                if (driver_exit) t->complete = valid && !lost && execed && (!linking || t->ran_linker);
                continue;
            }
            valid = false;
        }
        if (lost) valid = false;
        if ((syscall || seccomp) && execed && valid) valid = syscall_stop(t, pid, seccomp);
        // Keep stepping across an exec event if we still need execve's result.
        struct pending *p = valid && t->filtered ? slot(t, pid, false) : NULL;
        bool step = !t->filtered || (p != NULL && p->path != NULL);
        // LLD's exit_group can take a worker out of its exit stop before
        // we resume it. No further lookups are possible at that stop.
        if (ptrace(step ? PTRACE_SYSCALL : PTRACE_CONT, pid, 0, deliver) < 0 &&
            !(event == PTRACE_EVENT_EXIT && errno == ESRCH)) valid = false;
    }
    return NULL;
}

bool kovac_host_trace_supported(void) { return true; }

void *kovac_host_trace_start(int32_t pid, int32_t mode) {
    struct trace *t = calloc(1, sizeof *t);
    if (t == NULL) return NULL;
    t->root = pid;
    // An inherited sandbox can return ERRNO before TRACE, hiding failed
    // probes. Keep stepping in that case, including under the core limit filter.
    t->mode = mode;
    t->filter_driver = mode != KOVAC_TRACE_ALL && prctl(PR_GET_SECCOMP, 0, 0, 0, 0) == 0;
    atomic_init(&t->armed, false);
    if (sem_init(&t->ready, 0, pid != 0) != 0) {
        free(t);
        return NULL;
    }
    if (pthread_create(&t->thread, NULL, observe, t) != 0) {
        sem_destroy(&t->ready);
        free(t);
        return NULL;
    }
    return t;
}

size_t kovac_host_trace_join(void *trace) {
    struct trace *t = trace;
    // Also release the observer if the launch failed before the stop.
    sem_post(&t->ready);
    pthread_join(t->thread, NULL);
    sem_destroy(&t->ready);
    if (t->retry) return SIZE_MAX;
    return t->complete ? t->count : 0;
}

size_t kovac_host_trace_event(const void *trace, size_t at, uint8_t *path, size_t room, int64_t *words, size_t count) {
    const struct trace *t = trace;
    if (at >= t->count || count != 8) return 0;
    const struct event *e = t->events + at;
    size_t len = strlen(e->path);
    if (len > room) return 0;
    memcpy(path, e->path, len);
    memcpy(words, e->words, sizeof e->words);
    return len;
}

void kovac_host_trace_free(void *trace) {
    struct trace *t = trace;
    for (size_t i = 0; i < t->count; i++) free(t->events[i].path);
    for (size_t i = 0; i < TRACE_THREADS; i++) free(t->tasks[i].path);
    free(t->events);
    free(t);
}
