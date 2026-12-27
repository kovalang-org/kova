// ---- children ----
// A child's `pid` is its handle, from which its exit code is read and which the wait closes. It is in a job of its own with
// all it starts, which ends when this process does, however that is.

struct kovac_host_child {
    HANDLE process, job;
    struct kovac_host_child *next;
};

static struct kovac_host_child *kovac_host_children;
static SRWLOCK kovac_host_children_lock = SRWLOCK_INIT;

// The job of the child, or NULL; `take` makes it nobody's.
static HANDLE kovac_host_job_of(int32_t pid, bool take) {
    AcquireSRWLockExclusive(&kovac_host_children_lock);
    struct kovac_host_child **c = &kovac_host_children;
    while (*c != NULL && (*c)->process != kova_handle(pid)) c = &(*c)->next;
    struct kovac_host_child *const found = *c;
    const HANDLE job = found == NULL ? NULL : found->job;
    if (found != NULL && take) {
        *c = found->next;
        free(found);
    }
    ReleaseSRWLockExclusive(&kovac_host_children_lock);
    return job;
}

static bool kovac_host_job_ends_with_us(HANDLE job, bool on) {
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {.BasicLimitInformation.LimitFlags = on ? JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE : 0};
    return SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof limits);
}

// The environment of `count` entries, each with a NUL behind it; -1: this process's.
static uint8_t kovac_host_env(struct kova_env *e, const uint8_t *env, int64_t count) {
    if (count < 0) return kova_env_of(e, NULL, NULL, 0, "kova");
    kova_string *const steps = kova_alloc((size_t)(count + 1) * 2 * sizeof *steps, "kova"), *const values = steps + count + 1;
    size_t n = 1;
    // First without this process's, but for what no program does without.
    steps[0] = KOVA_STRING("*", 1);
    values[0] = KOVA_STRING("", 0);
    for (const char *from = (const char *)env; count > 0; count--, from += strlen(from) + 1) {
        const char *const cut = strchr(from, '=');
        if (cut == NULL || cut == from) continue;
        uint8_t *const name = kova_alloc((size_t)(cut - from) + 1, "kova");
        name[0] = '+';
        memcpy(name + 1, from, (size_t)(cut - from));
        steps[n] = KOVA_STRING(name, (size_t)(cut - from) + 1);
        values[n++] = KOVA_STRING(cut + 1, strlen(cut + 1));
    }
    const uint8_t failure = kova_env_of(e, steps, values, n, "kova");
    for (size_t i = 1; i < n; i++) free((void *)steps[i].ptr);
    free(steps);
    return failure;
}

// The child's handle for standard stream `i`: NULL where this process has none.
static uint8_t kovac_host_give(HANDLE *out, int i, int32_t fd) {
    *out = NULL;
    if (fd == -3) return kova_process_null(out);
    if (fd < 0) fd = i;
    const HANDLE h = fd > 2 ? kova_handle(fd) : GetStdHandle(fd == 0 ? STD_INPUT_HANDLE : fd == 1 ? STD_OUTPUT_HANDLE : STD_ERROR_HANDLE);
    if (h == NULL || h == INVALID_HANDLE_VALUE) return 0;
    if (DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), out, 0, TRUE, DUPLICATE_SAME_ACCESS)) return 0;
    *out = NULL;
    return kova_os_failure((kova_sys_error)GetLastError());
}

// It has no trace, and no handle can be kept at its number in a child.
int32_t kovac_host_spawn(const uint8_t *words, size_t words_len, size_t count, const uint8_t *env, size_t env_len,
                         int64_t env_count, const uint8_t *cwd, size_t cwd_len, const int32_t *stdio, size_t stdio_len,
                         const int32_t *keep, size_t keep_len, const uint8_t *exe_path, size_t exe_len,
                         void *trace, bool group, int32_t *pid, int32_t *exec_error) {
    (void)words_len, (void)env_len, (void)stdio_len, (void)keep, (void)trace, (void)group;
    *exec_error = 0;
    if (count == 0 || keep_len != 0) return ENOTSUP;
    kova_string *const args = kova_alloc(count * sizeof *args, "kova");
    for (size_t i = 0; i < count; i++) {
        args[i] = KOVA_STRING(words, strlen((const char *)words));
        words += args[i].len + 1;
    }
    struct kova_env e = {0};
    struct kova_path *base = NULL;
    wchar_t *dir = NULL, *path = NULL, *line = NULL;
    HANDLE from[3] = {NULL, NULL, NULL};
    struct kova_child c = {0};
    bool batch;
    uint8_t failure = kovac_host_env(&e, env, env_count);
    if (failure == 0 && cwd_len != 0) failure = kova_process_directory(KOVA_STRING(cwd, cwd_len), &base, &dir, "kova");
    if (failure == 0)
        failure = kova_process_program(exe_len != 0 ? KOVA_STRING(exe_path, exe_len) : args[0], args[0], args + 1, count - 1, &e, base, &path, &line, &batch, "kova");
    for (int i = 0; i < 3 && failure == 0; i++) failure = kovac_host_give(&from[i], i, stdio[i]);
    int32_t err = failure == KOVA_UNKNOWN_PROGRAM ? ENOENT : kovac_host_errno_code_of(failure);
    if (err == 0) {
        c.job = CreateJobObjectW(NULL, NULL);
        if (c.job == NULL || !kovac_host_job_ends_with_us(c.job, true)) err = kovac_host_errno_last();
    }
    if (err == 0) err = kovac_host_errno_code_of(kova_process_create(&c, path, line, &e, dir, from, "kova"));
    if (c.blocked != 0) err = (int32_t)c.blocked;
    for (int i = 0; i < 3; i++)
        if (from[i] != NULL) CloseHandle(from[i]);
    free(line);
    free(path);
    free(dir);
    free(base);
    free(e.at);
    free(args);
    if (err != 0) {
        if (c.job != NULL) CloseHandle(c.job);
        return err;
    }
    struct kovac_host_child *const made = kova_alloc(sizeof *made, "kova");
    AcquireSRWLockExclusive(&kovac_host_children_lock);
    *made = (struct kovac_host_child){c.process, c.job, kovac_host_children};
    kovac_host_children = made;
    ReleaseSRWLockExclusive(&kovac_host_children_lock);
    *pid = kovac_host_fd(c.process, 0);
    return 0;
}

int32_t kovac_host_wait_exited(int32_t pid) {
    return WaitForSingleObject(kova_handle(pid), INFINITE) == WAIT_OBJECT_0 ? 0 : kovac_host_errno_last();
}

int32_t kovac_host_wait(int32_t pid, int32_t *status) {
    int32_t err = kovac_host_wait_exited(pid);
    DWORD code = 0;
    if (err == 0 && !GetExitCodeProcess(kova_handle(pid), &code)) err = kovac_host_errno_last();
    const HANDLE job = kovac_host_job_of(pid, true);
    if (job != NULL) {
        // After a normal wait what it left running goes on, but never after an interruption.
        if (err == 0 && !kovac_host_interrupted()) (void)kovac_host_job_ends_with_us(job, false);
        CloseHandle(job);
    }
    CloseHandle(kova_handle(pid));
    *status = (int32_t)code;
    return err;
}

int32_t kovac_host_wait_tracked(int32_t pid, int32_t slot, bool program, int32_t *status) {
    (void)slot;
    const HANDLE events[] = {kova_handle(pid), program ? atomic_load(&kovac_host_force_event) : atomic_load(&kovac_host_asked_event)};
    if (events[1] != NULL && WaitForMultipleObjects(2, events, FALSE, INFINITE) == WAIT_OBJECT_0 + 1) {
        // The same status whether the console or this wait ends it first.
        const HANDLE job = kovac_host_job_of(pid, false);
        if (job != NULL) (void)TerminateJobObject(job, STATUS_CONTROL_C_EXIT);
    }
    const int32_t err = kovac_host_wait(pid, status);
    if (program && err == 0) kovac_host_program_ended(*status);
    return err;
}

int32_t kovac_host_fork(void) {
    errno = ENOSYS;
    return -1;
}

bool kovac_host_exited(int32_t pid) {
    return WaitForSingleObject(kova_handle(pid), 0) == WAIT_OBJECT_0;
}

bool kovac_host_killed(int32_t pid) {
    DWORD code;
    return GetExitCodeProcess(kova_handle(pid), &code) && kova_exit_signal(code) != 0;
}

void kovac_host_end_compiler(int32_t pid, bool interrupted) {
    // The console sends Ctrl-C to the children too.
    if (interrupted || kovac_host_interrupted()) WaitForSingleObject(kova_handle(pid), 200);
    kovac_host_kill(pid);
}

// With all it started, after its own end too: under a time limit nothing of it is to stay.
void kovac_host_kill(int32_t pid) {
    const HANDLE job = kovac_host_job_of(pid, false);
    if (job != NULL) (void)TerminateJobObject(job, KOVA_KILLED_CODE);
}

// Nothing asks a process to end that wasn't started to be asked.
void kovac_host_ask_to_end(int32_t pid) {
    kovac_host_kill(pid);
}

int32_t kovac_host_status_kind(int32_t status, int32_t *value) {
    const uint8_t signal = kova_exit_signal((DWORD)status);
    *value = signal != 0 ? signal : status;
    return signal != 0;
}

int32_t kovac_host_exit_watch(int32_t pid) {
    HANDLE watch;
    if (kovac_host_exited(pid)) return -1;
    if (!DuplicateHandle(GetCurrentProcess(), kova_handle(pid), GetCurrentProcess(), &watch, SYNCHRONIZE, FALSE, 0)) return -2;
    return kovac_host_fd(watch, 0);
}

// No orphan reaches this process, but the leader's job still names them: they end here, after it.
bool kovac_host_subreaper(void) {
    return true;
}

int64_t kovac_host_adopted(int32_t leader, int32_t *out, size_t out_len) {
    (void)out;
    (void)out_len;
    kovac_host_kill(leader);
    return 0;
}
