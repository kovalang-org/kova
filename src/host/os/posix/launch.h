// The launch state, signal dispositions, descriptors and exec.

static const int kovac_host_signals[3] = {SIGPIPE, SIGIO, SIGCHLD};

static int kovac_host_ascending(const void *a, const void *b) {
    const int32_t x = *(const int32_t *)a, y = *(const int32_t *)b;
    return (x > y) - (x < y);
}

// Reads the descriptor directory; `visit` sees each descriptor but the directory's own. -1
// where it can't be read.
static int kovac_host_each_fd(void (*visit)(int32_t fd, void *ctx), void *ctx) {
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

struct kovac_host_kept {
    int32_t *fds;
    size_t count, room;
    bool failed;
};

static void kovac_host_keep_inherited(int32_t fd, void *ctx) {
    struct kovac_host_kept *k = ctx;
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
static void kovac_host_take_launch(const char *command) {
    if (kovac_host_helper(command)) return;
    // Before there are worker threads. getumask is not available on every supported system.
    creation_mask = umask(0777);
    umask((mode_t)creation_mask);
    uint8_t mask = 0;
    for (int i = 0; i < 3; i++) {
        struct sigaction action;
        if (sigaction(kovac_host_signals[i], NULL, &action) != 0) continue;
        const bool ignored = action.sa_handler == SIG_IGN;
        if (ignored) mask |= (uint8_t)(1u << i);
        // Tools as well as programs must be waitable, for the compiler's whole life.
        if (kovac_host_signals[i] == SIGCHLD && (ignored || (action.sa_flags & SA_NOCLDWAIT))) {
            struct sigaction dfl;
            memset(&dfl, 0, sizeof dfl);
            dfl.sa_handler = SIG_DFL;
            sigemptyset(&dfl.sa_mask);
            sigaction(SIGCHLD, &dfl, NULL);
        }
    }
    if (!kovac_host_starts_programs(command)) return;
    kovac_host_launch.mask = mask;
    kovac_host_launch.status = 1;
    if (!kovac_host_keep_self()) return;
    kovac_host_launch.status = 2;
    struct kovac_host_kept kept = {NULL, 0, 0, false};
    if (kovac_host_each_fd(kovac_host_keep_inherited, &kept) != 0 || kept.failed) {
        free(kept.fds);
        return;
    }
    for (int i = 0; i < 3; i++) {
        if (fcntl(i, F_GETFD) >= 0) continue;
        if (open("/dev/null", O_RDWR | O_CLOEXEC) != i) {
            free(kept.fds);
            return;
        }
    }
    qsort(kept.fds, kept.count, sizeof *kept.fds, kovac_host_ascending);
    kovac_host_launch.fds = kept.fds;
    kovac_host_launch.count = kept.count;
    kovac_host_launch.status = 0;
}

void kovac_host_set_launch_signal(int32_t which, bool ignored) {
    if (which < 0 || which > 2) return;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = ignored ? SIG_IGN : SIG_DFL;
    sigemptyset(&action.sa_mask);
    sigaction(kovac_host_signals[which], &action, NULL);
}

bool kovac_host_closes_on_exec(int32_t fd) {
    const int flags = fcntl(fd, F_GETFD);
    return flags >= 0 && (flags & FD_CLOEXEC) != 0;
}

void kovac_host_close(int32_t fd) {
    close(fd);
}

struct kovac_host_listed {
    int32_t *out;
    size_t room, count;
};

static void kovac_host_list(int32_t fd, void *ctx) {
    struct kovac_host_listed *l = ctx;
    if (l->count < l->room) l->out[l->count] = fd;
    l->count++;
}

int64_t kovac_host_open_fds(int32_t *out, size_t out_len) {
    struct kovac_host_listed listed = {out, out_len, 0};
    if (kovac_host_each_fd(kovac_host_list, &listed) != 0) return -1;
    return (int64_t)listed.count;
}

// The words, NUL-separated, as a NULL-ended array of pointers into a copy; NULL where memory ran out.
static char **kovac_host_words(const uint8_t *words, size_t words_len, size_t count, char **copy) {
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

int32_t kovac_host_exec(const uint8_t *words, size_t words_len, size_t count) {
    char *copy;
    char **argv = kovac_host_words(words, words_len, count, &copy);
    if (argv == NULL) return ENOMEM;
    execve(argv[0], argv + 1, environ);
    const int err = errno;
    free(argv);
    free(copy);
    return err;
}

// An exit code has 8 bits, which `main` returns whole.
void kovac_host_end_as_program(void) {}

// Unlike a command in a pipeline, a server must unwind on EPIPE. If
// stdout fills, a client closing stdin must still let the server stop.
int32_t kovac_host_lsp_write(const uint8_t *text, size_t len) {
    struct pollfd fds[] = {{STDOUT_FILENO, POLLOUT, 0}, {STDIN_FILENO, 0, 0}};
    int ready = poll(fds, 2, 100);
    if (ready < 0) return errno == EINTR ? 0 : -1;
    if (ready == 0) return 0;
    if (!(fds[0].revents & POLLOUT)) return -1;
    const ssize_t n = write(STDOUT_FILENO, text, len < PIPE_BUF ? len : PIPE_BUF);
    if (n < 0 && (errno == EINTR || errno == EAGAIN)) return 0;
    return n > 0 ? (int32_t)n : -1;
}

void kovac_host_write_stderr(const uint8_t *text, size_t text_len) {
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

_Noreturn void kovac_host_exit(int32_t status) {
    _exit(status);
}

int32_t kovac_host_pid(void) {
    return (int32_t)getpid();
}

size_t kovac_host_environ_count(void) {
    size_t n = 0;
    while (environ[n] != NULL) n++;
    return n;
}

size_t kovac_host_environ_entry(size_t i, uint8_t *out, size_t out_len) {
    const size_t n = strlen(environ[i]);
    if (n <= out_len) memcpy(out, environ[i], n);
    return n;
}

static sigset_t kovac_host_start_mask;
static struct rlimit kovac_host_start_files;
static bool kovac_host_have_files;

// The signal mask and the open-file limit this process started with, before the runtime's
// start-up, which raises the limit on macOS.
__attribute__((constructor)) static void kovac_host_take_mask(void) {
    sigprocmask(SIG_SETMASK, NULL, &kovac_host_start_mask);
    kovac_host_have_files = getrlimit(RLIMIT_NOFILE, &kovac_host_start_files) == 0;
}

void kovac_host_restore_open_files(void) {
    struct rlimit now;
    if (!kovac_host_have_files || getrlimit(RLIMIT_NOFILE, &now) != 0) return;
    if (now.rlim_cur == kovac_host_start_files.rlim_cur) return;
    now.rlim_cur = kovac_host_start_files.rlim_cur;
    setrlimit(RLIMIT_NOFILE, &now);
}
