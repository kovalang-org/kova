// Exercise the real runtime in this translation unit so assertions can
// inspect private scheduler state without a test API in the shipped ABI.
struct kova_word_lock;
static void dropped(struct kova_word_lock *lock);
#define KOVA_WORD_LOCK_DROP(l) dropped(l)
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "multi-worker fixture";
static _Thread_local struct epoll_event replay;
int __real_epoll_wait(int fd, struct epoll_event *, int, int);

static void start(void *self, void *task) {
    (void)self;
    kova_os_task_thread(task, site);
}

static void open_group(struct kova_group *g) {
    kova_group_open(g, NULL, start, NULL, true);
    kova_io_open(g, true, site);
}

static void closed(int fd) {
    assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF);
}

static void end_group(struct kova_group *g) {
    int fds[KOVA_INTERNAL_IO_WORKERS][2];
    for (size_t i = 0; i < KOVA_INTERNAL_IO_WORKERS; i++) {
        const struct kova_io_worker *w = &g->io_worker->pool->workers[i];
        fds[i][0] = w->epoll;
        fds[i][1] = w->wake.wakeup.os[0];
    }
    kova_group_end(g);
    assert(kova_io_owner == NULL && kova_io_current == NULL && kova_io_group == NULL);
    assert(g->stop.waits == NULL);
    for (size_t i = 0; i < KOVA_INTERNAL_IO_WORKERS; i++) {
        closed(fds[i][0]);
        closed(fds[i][1]);
    }
}

static void pair(int fds[2]) {
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, fds) == 0);
}

// The blocking calls as /proc names them: arm64 has only epoll_pwait and ppoll, whose third
// argument is the timeout's address, null for none, where poll's is -1 milliseconds.
#ifdef SYS_epoll_wait
#define SLEEP_EPOLL SYS_epoll_wait
#define SLEEP_POLL SYS_poll
#define NO_POLL_TIMEOUT (-1)
#else
#define SLEEP_EPOLL SYS_epoll_pwait
#define SLEEP_POLL SYS_ppoll
#define NO_POLL_TIMEOUT 0
#endif

static void await_sleep(pid_t tid, long call, int fd) {
    char path[96];
    snprintf(path, sizeof path, "/proc/self/task/%d/syscall", tid);
    const uint64_t until = kova_sys_monotonic() + 3000000000;
    do {
        FILE *f = fopen(path, "r");
        assert(f != NULL);
        long actual = -1;
        unsigned long a, b, c, d;
        const int n = fscanf(f, "%ld %lx %lx %lx %lx", &actual, &a, &b, &c, &d);
        fclose(f);
        if (n == 5 && actual == call &&
            (call == SLEEP_POLL ? (int)c == NO_POLL_TIMEOUT : (int)a == fd && (int)d == -1)) return;
        sched_yield();
    } while (kova_sys_monotonic() < until);
    assert(!"thread did not enter the blocking syscall");
}

struct job {
    struct kova_task task;
    void (*run)(struct job *);
    void *arg;
    int value;
};

static void run_job(struct kova_task *t) {
    struct job *j = (struct job *)t;
    assert(kova_io_current != NULL && kova_task_now == t);
    j->run(j);
}

static void spawn(struct kova_group *g, void (*run)(struct job *), void *arg,
                  int value, bool kept, void (*drop)(struct kova_task *)) {
    struct job *j = kova_alloc(sizeof *j, site);
    *j = (struct job){.run = run, .arg = arg, .value = value};
    kova_spawn(g, &j->task, run_job, drop, NULL, kept, site);
}

static void write_closed(struct job *j) {
    assert((kova_io_owner == j->task.group->io_worker) == (j->value == 0));
    assert(kova_os_print_write(NULL, true, (const uint8_t *)"closed", 6, site) == 2 && errno == EBADF);
}

static void closed_stdio(void) {
    const int streams[] = {STDIN_FILENO, STDERR_FILENO};
    int saved[2];
    for (size_t i = 0; i < 2; i++) {
        saved[i] = fcntl(streams[i], F_DUPFD_CLOEXEC, 3);
        assert(saved[i] >= 3 && close(streams[i]) == 0);
    }
    // Worker fds are now allocated site group open, before the first write.
    struct kova_group g;
    open_group(&g);
    for (size_t i = 0; i < KOVA_INTERNAL_IO_WORKERS; i++) {
        const struct kova_io_worker *w = &g.io_worker->pool->workers[i];
        assert(w->epoll > STDERR_FILENO && w->wake.wakeup.os[0] > STDERR_FILENO);
    }
    spawn(&g, write_closed, NULL, 0, false, NULL);
    spawn(&g, write_closed, NULL, 1, false, NULL);
    end_group(&g);
    for (size_t i = 0; i < 2; i++) {
        closed(streams[i]);
        assert(dup2(saved[i], streams[i]) == streams[i] && close(saved[i]) == 0);
    }
}

struct join_case {
    struct kova_group group;
    struct kova_sock *socket;
    int peer, cleaned;
    pid_t root, remote;
};

static void group_count(struct kova_group *g, size_t count, bool subscribed) {
    for (;;) {
        kova_word_lock_take(&g->lock);
        const bool hit = g->unfinished == count;
        if (hit) {
            assert((g->parked != NULL) == subscribed);
            if (subscribed) assert(__atomic_load_n(&g->parked->notified, __ATOMIC_ACQUIRE));
        }
        kova_word_lock_drop(&g->lock);
        if (hit) return;
        sched_yield();
    }
}

static void release_join(struct join_case *p) {
    assert(write(p->peer, "x", 1) == 1);
}

static _Thread_local struct join_case *before_suspend;
// Every unlock of a runtime lock, as a wrapped pthread_mutex_unlock.
static void dropped(struct kova_word_lock *lock) {
    struct join_case *p = before_suspend;
    const bool release = p != NULL && lock == &p->group.lock && p->group.parked != NULL;
    kova_word_lock_release(lock);
    if (release) {
        before_suspend = NULL;
        assert(kova_io_owner->parked == NULL); // Registered site the source, not yet suspended.
        release_join(p);
        group_count(&p->group, 0, true);
    }
}

static void *release_asleep(void *arg) {
    struct join_case *p = arg;
    await_sleep(p->root, SLEEP_EPOLL, p->group.io_worker->epoll);
    kova_word_lock_take(&p->group.lock);
    assert(p->group.unfinished == 1 && p->group.parked->owner == &p->group.io_worker->wake);
    kova_word_lock_drop(&p->group.lock);
    release_join(p);
    return NULL;
}

static void nested(struct job *j) {
    assert(j->value == gettid());
}

static void join_job(struct job *j) {
    struct join_case *p = j->arg;
    uint8_t byte = 0;
    if (j->value == 1) assert(gettid() == p->root);
    else {
        const pid_t me = gettid();
        assert(me != p->root && kova_io_owner == &p->group.io_worker->pool->workers[1]);
        __atomic_store_n(&p->remote, me, __ATOMIC_RELEASE);
        assert(kova_native_os_net_read(NULL, NULL, p->socket, &(struct kova_native_mut_bytes){&byte, 1}, site) == 1 && byte == 'x');
        assert(gettid() == me && kova_task_now == &j->task);
        struct kova_group g;
        open_group(&g);
        assert(g.io_worker == kova_io_owner && kova_io_group == &p->group);
        spawn(&g, nested, NULL, me, false, NULL);
        kova_group_end(&g);
        assert(gettid() == me);
        kova_os_net_drop(p->socket, 1, site);
    }
    j->value *= 20;
}

static void drop_kept(struct kova_task *t) {
    const struct job *j = (struct job *)t;
    struct join_case *p = j->arg;
    assert(gettid() == p->root && kova_io_current == NULL);
    assert(j->value == (p->cleaned + 1) * 20);
    p->cleaned++;
}

static void joins(void) {
    for (int phase = 0; phase < 3; phase++) {
        int fds[2];
        pair(fds);
        struct join_case p = {.socket = kova_sock_new(NULL, fds[0], true, site), .peer = fds[1], .root = gettid()};
        open_group(&p.group);
        spawn(&p.group, join_job, &p, 1, true, drop_kept);
        spawn(&p.group, join_job, &p, 2, true, drop_kept);
        kova_io_after_accept(site); // Finish the root-local job without joining.
        pid_t tid;
        while ((tid = __atomic_load_n(&p.remote, __ATOMIC_ACQUIRE)) == 0) sched_yield();
        await_sleep(tid, SLEEP_EPOLL, p.group.io_worker->pool->workers[1].epoll);
        group_count(&p.group, 1, false);
        pthread_t helper;
        if (phase == 0) {
            release_join(&p);
            group_count(&p.group, 0, false);
        } else if (phase == 1) before_suspend = &p;
        else assert(pthread_create(&helper, NULL, release_asleep, &p) == 0);
        kova_group_wait(&p.group);
        assert(before_suspend == NULL && p.group.parked == NULL && p.cleaned == 0);
        assert(((struct job *)p.group.first)->value == 20);
        assert(((struct job *)p.group.first->next)->value == 40);
        if (phase == 2) assert(pthread_join(helper, NULL) == 0);
        end_group(&p.group);
        assert(p.cleaned == 2);
        closed(fds[0]);
        assert(read(fds[1], &(char){0}, 1) == 0);
        close(fds[1]);
    }
}

struct split_case {
    struct kova_sock *socket, *native_socket;
    struct kova_stop stop;
    pid_t root, writer, native;
};

static void read_half(struct job *j) {
    struct split_case *p = j->arg;
    assert(gettid() == p->root);
    uint8_t byte = 0;
    assert(kova_native_os_net_read(NULL, NULL, p->socket, &(struct kova_native_mut_bytes){&byte, 1}, site) == 1 && byte == 'r');
    kova_os_net_drop(p->socket, 1, site);
}

static void write_half(struct job *j) {
    struct split_case *p = j->arg;
    const pid_t tid = gettid();
    assert(tid != p->root);
    __atomic_store_n(&p->writer, tid, __ATOMIC_RELEASE);
    size_t sent;
    assert(kova_native_os_net_write_counted_ref(NULL, &p->stop, p->socket, &(struct kova_native_bytes){(const uint8_t *)"y", 1}, &sent, site) == KOVA_CANCELLED);
    assert(sent == 0 && gettid() == tid);
    kova_os_net_drop(p->socket, 2, site);
}

static void *native_read(void *arg) {
    struct split_case *p = arg;
    assert(kova_io_owner == NULL);
    __atomic_store_n(&p->native, gettid(), __ATOMIC_RELEASE);
    uint8_t byte = '!';
    assert(kova_native_os_net_read(NULL, &p->stop, p->native_socket, &(struct kova_native_mut_bytes){&byte, 1}, site) == -KOVA_CANCELLED && byte == '!');
    kova_waiter_close();
    return NULL;
}

static void shared_fd_and_stop(void) {
    int fds[2], other[2];
    pair(fds);
    pair(other);
    char data[1024] = {0};
    size_t filled = 0;
    for (ssize_t n; (n = write(fds[0], data, sizeof data)) > 0;) filled += (size_t)n;
    assert(filled && errno == EAGAIN);
    struct split_case p = {.socket = kova_sock_new(NULL, fds[0], false, site), .root = gettid(),
                           .native_socket = kova_sock_new(NULL, other[0], true, site), .stop.until = UINT64_MAX};
    struct kova_group g;
    open_group(&g);
    spawn(&g, read_half, &p, 0, false, NULL);
    spawn(&g, write_half, &p, 0, false, NULL);
    kova_io_after_accept(site);
    assert(g.io_worker->parked->arms[0].fd->fd == fds[0]);
    pthread_t native;
    assert(pthread_create(&native, NULL, native_read, &p) == 0);
    pid_t writer, reader;
    while ((writer = __atomic_load_n(&p.writer, __ATOMIC_ACQUIRE)) == 0) sched_yield();
    while ((reader = __atomic_load_n(&p.native, __ATOMIC_ACQUIRE)) == 0) sched_yield();
    await_sleep(writer, SLEEP_EPOLL, g.io_worker->pool->workers[1].epoll);
    await_sleep(reader, SLEEP_POLL, -1);
    assert(__atomic_load_n(&p.socket->io_waits, __ATOMIC_RELAXED) == 2);
    kova_os_stop_request(&p.stop, site);
    assert(pthread_join(native, NULL) == 0);
    group_count(&g, 1, false);
    assert(__atomic_load_n(&p.socket->io_waits, __ATOMIC_RELAXED) == 1);
    assert(fcntl(fds[0], F_GETFD) >= 0); // Remote half-close cannot close the root's fd.
    size_t drained = 0;
    for (ssize_t n; (n = read(fds[1], data, sizeof data)) > 0;) drained += (size_t)n;
    assert(drained == filled && read(fds[1], data, 1) == 0);
    assert(write(fds[1], "r", 1) == 1);
    struct epoll_event old;
    assert(__real_epoll_wait(g.io_worker->epoll, &old, 1, 1000) == 1);
    assert(old.data.u64 == g.io_worker->parked->arms[0].fd->token && (old.events & EPOLLIN));
    replay = old;
    kova_group_wait(&g);
    closed(fds[0]);

    // A different open socket gets the exact old number, in the same pool.
    // Even replaying actual old kernel readiness must not retire the new arm.
    assert(dup2(other[0], fds[0]) == fds[0]);
    assert(close(other[0]) == 0);
    p.native_socket->fd = fds[0];
    p.socket = p.native_socket;
    replay = old;
    spawn(&g, read_half, &p, 0, false, NULL);
    kova_io_after_accept(site);
    assert(replay.data.u64 == 0 && g.io_worker->parked != NULL);
    assert(g.io_worker->parked->arms[0].fd->token != old.data.u64);
    assert(write(other[1], "r", 1) == 1);
    end_group(&g);
    closed(fds[0]);
    assert(close(other[1]) == 0);
    close(fds[1]);
}

static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t change = PTHREAD_COND_INITIALIZER;
static bool held;
static unsigned at_gate;

static void hold_remotes(void) {
    pthread_mutex_lock(&gate);
    held = true;
    at_gate = 0;
    pthread_mutex_unlock(&gate);
}

static void await_remotes(void) {
    pthread_mutex_lock(&gate);
    while (at_gate != KOVA_INTERNAL_IO_WORKERS - 1) pthread_cond_wait(&change, &gate);
    pthread_mutex_unlock(&gate);
}

static void release_remotes(void) {
    pthread_mutex_lock(&gate);
    held = false;
    pthread_cond_broadcast(&change);
    pthread_mutex_unlock(&gate);
}

int __wrap_epoll_wait(int fd, struct epoll_event *events, int count, int ms) {
    if (replay.data.u64 != 0) {
        assert(count > 1);
        *events = replay;
        replay.data.u64 = 0;
        return 1;
    }
    struct kova_io_worker *w = kova_io_owner;
    if (ms == -1 && w != &w->pool->workers[0]) {
        pthread_mutex_lock(&gate);
        if (held) {
            assert(w->parked == NULL);
            at_gate++;
            pthread_cond_broadcast(&change);
            while (held) pthread_cond_wait(&change, &gate);
        }
        pthread_mutex_unlock(&gate);
    }
    return __real_epoll_wait(fd, events, count, ms);
}

static void must_skip(struct kova_task *t) {
    (void)t;
    assert(!"a cancelled admitted task started");
}

struct discard {
    size_t *counts;
    bool seen;
};

static void count_discard(struct kova_task *t) {
    struct discard *d = ((struct job *)t)->arg;
    const struct kova_io_pool *pool = t->group->io_worker->pool;
    assert(kova_io_current != NULL && kova_task_now == t);
    assert(!__atomic_exchange_n(&d->seen, true, __ATOMIC_RELAXED));
    // Exactly one worker can write each element, read by root after join.
    d->counts[kova_io_owner - pool->workers]++;
}

static void staging_and_skip(void) {
    size_t counts[KOVA_INTERNAL_IO_WORKERS] = {0};
    const size_t total = KOVA_INTERNAL_IO_WORKERS * kova_io_remote_staging + 3;
    struct discard records[total];
    struct kova_group g;
    hold_remotes();
    open_group(&g);
    await_remotes();
    for (size_t i = 0; i < total; i++) {
        struct job *j = kova_alloc(sizeof *j, site);
        records[i] = (struct discard){.counts = counts};
        j->arg = &records[i];
        kova_spawn(&g, &j->task, must_skip, NULL, count_discard, false, site);
    }
    struct kova_io_pool *pool = g.io_worker->pool;
    kova_word_lock_take(&pool->lock);
    assert(pool->workers[0].queued == kova_io_remote_staging + 3);
    for (size_t i = 1; i < KOVA_INTERNAL_IO_WORKERS; i++)
        assert(pool->workers[i].queued == kova_io_remote_staging);
    kova_word_lock_drop(&pool->lock);
    assert(g.unfinished == total && g.pending == NULL);
    kova_group_cancel(&g);
    release_remotes();
    end_group(&g);
    for (size_t i = 0; i < total; i++) assert(__atomic_load_n(&records[i].seen, __ATOMIC_RELAXED));
    assert(counts[0] == kova_io_remote_staging + 3);
    for (size_t i = 1; i < KOVA_INTERNAL_IO_WORKERS; i++)
        assert(counts[i] == kova_io_remote_staging);
}

struct term_case {
    struct kova_stop *shutdown;
    struct kova_sock *sockets[3];
    pid_t root;
    int epoll;
    struct kova_group *group;
    bool ran[3];
};

static void session(struct job *j) {
    struct term_case *p = j->arg;
    assert(gettid() == p->root || j->value != 0);
    assert(!p->ran[j->value]);
    p->ran[j->value] = true;
    if (j->value == 0) assert(kova_stop_reason(p->shutdown) == 0);
    else assert(kova_stop_reason(p->shutdown) == KOVA_CANCELLED);
    struct kova_sock *s = p->sockets[j->value];
    uint8_t byte = '?';
    assert(kova_native_os_net_read(NULL, p->shutdown, s, &(struct kova_native_mut_bytes){&byte, 1}, site) == -KOVA_CANCELLED && byte == '?');
    kova_os_net_drop(s, 2, site);
    kova_os_net_drop(s, 1, site);
}

static void *terminate(void *arg) {
    const struct term_case *p = arg;
    await_sleep(p->root, SLEEP_EPOLL, p->epoll);
    assert(kill(getpid(), SIGTERM) == 0);
    return NULL;
}

static void *release_queue(void *arg) {
    const struct term_case *p = arg;
    await_sleep(p->root, SLEEP_EPOLL, p->epoll);
    kova_word_lock_take(&p->group->lock);
    assert(p->group->unfinished > 0 && p->group->parked != NULL);
    kova_word_lock_drop(&p->group->lock);
    release_remotes();
    return NULL;
}

static void term_with_queue(void) {
    struct term_case p = {.shutdown = kova_os_stop_on(NULL, UINT64_C(1) << (SIGTERM - 1), site), .root = gettid()};
    int fds[3][2];
    for (int i = 0; i < 3; i++) {
        pair(fds[i]);
        p.sockets[i] = kova_sock_new(NULL, fds[i][0], false, site);
    }
    hold_remotes();
    struct kova_group g;
    open_group(&g);
    struct kova_io_pool *pool = g.io_worker->pool;
    p.epoll = g.io_worker->epoll;
    p.group = &g;
    await_remotes();
    kova_group_limit(&g, 2, site);
    for (int i = 0; i < 3; i++) spawn(&g, session, &p, i, false, NULL);
    assert(g.pending != NULL && g.slots == 0 && g.unfinished == 3);
    kova_word_lock_take(&pool->lock);
    assert(pool->workers[1].queued == 1);
    kova_word_lock_drop(&pool->lock);
    kova_io_after_accept(site); // Start and park the locally admitted task.
    assert(g.io_worker->parked != NULL && p.ran[0]);
    pthread_t native;
    assert(pthread_create(&native, NULL, terminate, &p) == 0);
    assert(kova_io_park(-1, 0, NULL, p.shutdown, site));
    assert(pthread_join(native, NULL) == 0 && kova_stop_reason(p.shutdown) == KOVA_CANCELLED);
    // TERM stops capabilities; it doesn't skip admitted or capped records.
    // All remote dispatchers are still held and the pending task can now promote.
    assert(!g.skip && !p.ran[1]);
    kova_word_lock_take(&pool->lock);
    assert(pool->workers[1].queued == 1);
    kova_word_lock_drop(&pool->lock);
    assert(pthread_create(&native, NULL, release_queue, &p) == 0);
    kova_group_wait(&g);
    assert(pthread_join(native, NULL) == 0);
    end_group(&g);
    kova_os_stop_drop(p.shutdown, site);
    for (int i = 0; i < 3; i++) {
        assert(p.ran[i] && read(fds[i][1], &(char){0}, 1) == 0);
        closed(fds[i][0]);
        close(fds[i][1]);
    }
}

int main(void) {
    kova_start();
    closed_stdio();
    puts("worker epoll and eventfd initialization preserves closed stdio");
    joins();
    puts("cross-worker last-child completion before registration, before suspend and in epoll_wait");
    shared_fd_and_stop();
    puts("cross-worker split fd, half-close, mixed stop, and stale readiness after fd reuse");
    staging_and_skip();
    puts("bounded remote staging, root fallback and once-only discard of admitted records");
    term_with_queue();
    puts("real TERM with an occupied worker inbox and a capped group queue");
}
