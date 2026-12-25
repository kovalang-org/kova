// Exercise the real runtime in this translation unit so assertions can
// inspect private scheduler state without a test API in the shipped ABI.
struct kova_word_lock;
static void dropped(struct kova_word_lock *lock);
#define KOVA_WORD_LOCK_DROP(l) dropped(l)
#include "runtime/object.c"
#include <assert.h>

static const char site[] = "lookup race fixture";
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static const char *scenario;
static unsigned entered, published, freed;
#ifndef KOVA_INTERNAL_IO_EPOLL
static unsigned subscribed; // The threaded helper's gate; see `dropped`.
#endif
static bool released;
static struct addrinfo *owned;
static _Thread_local struct kova_word_lock *publishing;
static bool forced;

// Resolver order is IPv6, IPv4, regardless of the machine's localhost order.
static struct sockaddr ipv6 = {.sa_family = AF_INET6}, ipv4 = {.sa_family = AF_INET};
static struct addrinfo ordered[] = {
    {.ai_family = AF_INET6, .ai_addr = &ipv6, .ai_next = &ordered[1]},
    {.ai_family = AF_INET, .ai_addr = &ipv4},
};
static struct kova_stop *stop_at_socket;
static unsigned attempts, ordered_frees;

static void await(unsigned *counter, unsigned n) {
    pthread_mutex_lock(&gate);
    while (*counter < n) pthread_cond_wait(&changed, &gate);
    pthread_mutex_unlock(&gate);
}

static void release(void) {
    pthread_mutex_lock(&gate);
    released = true;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

int __real_getaddrinfo(const char *, const char *, const struct addrinfo *, struct addrinfo **);
void __real_freeaddrinfo(struct addrinfo *);

int __wrap_getaddrinfo(const char *host, const char *service, const struct addrinfo *hints, struct addrinfo **out) {
    if (hints->ai_flags & AI_NUMERICHOST) {
        errno = EADDRINUSE; // Deliberately different from helper's errno.
        return EAI_NONAME;
    }
    assert(kova_in_dns_lookup);
    struct kova_lookup *job = (void *)((char *)host - offsetof(struct kova_lookup, host));
    publishing = &job->lock;
#ifdef KOVA_INTERNAL_IO_EPOLL
    assert(kova_io_group == NULL);
    publishing = &kova_native.lock;
#endif
    pthread_mutex_lock(&gate);
    entered++;
    pthread_cond_broadcast(&changed);
#ifndef KOVA_INTERNAL_IO_EPOLL
    // The first lookup completes only once its caller has published its
    // subscription and unlocked, before it parks (see `dropped`).
    if (strcmp(scenario, "errors") == 0 && entered == 1)
        while (subscribed == 0) pthread_cond_wait(&changed, &gate);
#endif
    int err;
    if (strcmp(host, "hold.fixture") == 0) {
        while (!released) pthread_cond_wait(&changed, &gate);
        assert(strcmp(host, "hold.fixture") == 0 && strcmp(service, "0") == 0);
        assert(hints->ai_family == AF_UNSPEC && hints->ai_socktype == SOCK_STREAM);
        assert(hints->ai_flags == (AI_NUMERICSERV | AI_PASSIVE));
        struct addrinfo numeric = *hints;
        numeric.ai_flags |= AI_NUMERICHOST;
        err = __real_getaddrinfo("127.0.0.1", service, &numeric, out);
        assert(err == 0 && owned == NULL);
        owned = *out;
    } else if (strcmp(host, "system.fixture") == 0) {
        err = EAI_SYSTEM;
    } else if (strcmp(host, "order.fixture") == 0) {
        *out = ordered;
        err = 0;
    } else {
        assert(strcmp(host, "missing.fixture") == 0); // Queued/space jobs must not run.
        err = EAI_NONAME;
    }
    pthread_mutex_unlock(&gate);
    errno = EACCES;
    return err;
}

void __wrap_freeaddrinfo(struct addrinfo *p) {
    if (p == ordered) {
        ordered_frees++;
        return;
    }
    pthread_mutex_lock(&gate);
    assert(p == owned && p != NULL && freed == 0);
    __real_freeaddrinfo(p);
    owned = NULL;
    freed++;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&gate);
}

// Every unlock of a runtime lock, as a wrapped pthread_mutex_unlock.
static void dropped(struct kova_word_lock *lock) {
    bool before_suspend = false;
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_current != NULL && lock == &kova_native.lock && strcmp(scenario, "errors") == 0 && !forced) {
        // The helper can't have completed before this subscription: enqueue
        // and first registration hold the same lock. Publish *now*, before
        // the waiter even gets linked into the dispatcher's parked list.
        assert(kova_native.count == 1);
        assert(((struct kova_lookup *)kova_native.jobs[0]->data)->waiter != NULL);
        for (struct kova_io_wait *w = kova_io_current->owner->parked; w != NULL; w = w->next)
            assert(w->fiber != kova_io_current);
        before_suspend = forced = true;
    }
#else
    if (lock != publishing && __atomic_load_n(&kova_me.note, __ATOMIC_RELAXED) == KOVA_NOTE_IDLE &&
        strcmp(scenario, "errors") == 0 && !forced) {
        // The caller's unlock between publishing its subscription and parking:
        // the helper completes now, and the park must not lose its notification.
        struct kova_lookup *l = (void *)((char *)lock - offsetof(struct kova_lookup, lock));
        assert(l->waiter == &kova_me && !l->done);
        before_suspend = forced = true;
    }
#endif
    const bool just_published = lock == publishing;
    kova_word_lock_release(lock);
    if (just_published) {
        publishing = NULL;
        pthread_mutex_lock(&gate);
        published++;
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&gate);
    }
    if (before_suspend) {
#ifndef KOVA_INTERNAL_IO_EPOLL
        pthread_mutex_lock(&gate);
        subscribed++;
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&gate);
#endif
        await(&published, 1);
    }
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static unsigned workers;
int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
int __wrap_pthread_create(pthread_t *id, const pthread_attr_t *attr, void *(*start)(void *), void *arg) {
    if (start == kova_io_native_worker) workers++;
    return __real_pthread_create(id, attr, start, arg);
}

static uint64_t clock_advance;
int __real_clock_gettime(clockid_t clock, struct timespec *ts);
int __wrap_clock_gettime(clockid_t clock, struct timespec *ts) {
    const int rc = __real_clock_gettime(clock, ts);
    if (rc == 0 && clock == CLOCK_MONOTONIC) ts->tv_sec += __atomic_load_n(&clock_advance, __ATOMIC_RELAXED);
    return rc;
}

#endif

// Only the address-order scenario may try a bind or connect. Use real fds
// but script the outcomes, including IPv6 when the kernel has it disabled.
int __real_socket(int family, int type, int protocol);
int __wrap_socket(int family, int type, int protocol) {
    assert(strcmp(scenario, "addresses") == 0);
    assert(family == AF_INET || family == AF_INET6);
    if (stop_at_socket != NULL) kova_os_stop_request(stop_at_socket, site);
    return __real_socket(AF_INET, type, protocol);
}

int __wrap_bind(int fd, const struct sockaddr *address, socklen_t len) {
    (void)fd; (void)len;
    assert(strcmp(scenario, "addresses") == 0 && attempts < 2);
    assert(address == (attempts++ == 0 ? &ipv4 : &ipv6));
    errno = address == &ipv4 ? EADDRINUSE : EACCES;
    return -1;
}
int __wrap_connect(int fd, const struct sockaddr *address, socklen_t len) {
    (void)fd; (void)len;
    assert(strcmp(scenario, "addresses") == 0 && attempts < 2);
    assert(address == (attempts++ == 0 ? &ipv6 : &ipv4));
    errno = address == &ipv6 ? EACCES : ECONNREFUSED;
    return -1;
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static void start(void *self, void *job) {
    (void)self;
    kova_os_task_thread(job, site);
}

static void open_group(struct kova_group *g) {
    kova_group_open(g, NULL, start, NULL, true);
    kova_io_open(g, true, site);
}
#endif

static void errors(void) {
    struct addrinfo *found = NULL;
    assert(kova_net_resolve("system.fixture", 0, false, NULL, &found, site) == 6 && found == NULL);
    assert(kova_net_resolve("missing.fixture", 0, true, NULL, &found, site) == KOVA_NET_UNKNOWN_HOST && found == NULL);
    await(&published, 2);
    assert(entered == 2 && forced);
}

static void addresses(struct kova_task *t) {
    (void)t;
    kova_string address = {(const uint8_t *)"order.fixture:0", sizeof "order.fixture:0" - 1, 0};
    for (unsigned i = 0; i < 4; i++) {
        const bool listen = i % 2 == 0;
        struct kova_stop stop = {.until = UINT64_MAX};
        const bool late_stop = i >= 2;
        stop_at_socket = late_stop ? &stop : NULL;
        attempts = 0;
        void *out = NULL;
        const uint8_t r = listen ? kova_native_os_net_listen(NULL, &stop, &address, &out, site)
                                 : kova_native_os_net_connect(NULL, &stop, &address, &out, site);
        stop_at_socket = NULL;
        assert(out == NULL && ordered_frees == i + 1);
#ifdef KOVA_INTERNAL_IO_EPOLL
        if (late_stop) {
            assert(r == KOVA_CANCELLED && attempts == 0);
            continue;
        }
#endif
        assert(r == (listen ? 6 /* PermissionDenied */ : KOVA_NET_REFUSED) && attempts == 2);
    }
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static void errors_job(struct kova_task *t) {
    (void)t;
    errors();
}

struct lookup_task {
    struct kova_task task;
    struct kova_stop *stop;
    const char *name;
    uint8_t *answer;
    bool listen;
};

static void try_open(struct kova_task *t) {
    struct lookup_task *job = (void *)t;
    char address[64];
    snprintf(address, sizeof address, "%s:0", job->name);
    kova_string input = {(const uint8_t *)address, strlen(address), 0};
    void *socket = job;
    *job->answer = job->listen ? kova_native_os_net_listen(NULL, job->stop, &input, &socket, site)
                              : kova_native_os_net_connect(NULL, job->stop, &input, &socket, site);
    assert(socket == job);
}

static void start_open(struct kova_group *g, const char *name, struct kova_stop *stop, uint8_t *answer, bool listen) {
    struct lookup_task *job = kova_alloc(sizeof *job, site);
    *job = (struct lookup_task){.stop = stop, .name = name, .answer = answer, .listen = listen};
    kova_spawn(g, &job->task, try_open, NULL, NULL, false, site);
    kova_io_after_accept(site);
}

static void stopped(bool expiry, bool helper_claims_first) {
    struct kova_group g;
    open_group(&g);
    struct kova_stop stops[3] = {0};
    const char *names[] = {"hold.fixture", "queued.fixture", "space.fixture"};
    if (helper_claims_first) names[2] = "missing.fixture"; // Live admission must move forward.
    uint8_t answers[3] = {0};
    const uint64_t until = expiry ? kova_sys_monotonic() + 60000000000 : UINT64_MAX;
    for (size_t i = 0; i < 3; i++) {
        stops[i] = (struct kova_stop){.until = until, .due = KOVA_TIMED_OUT};
        start_open(&g, names[i], helper_claims_first && i == 2 ? NULL : &stops[i], &answers[i], i != 1);
        if (i == 0) await(&entered, 1);
    }
    kova_word_lock_take(&kova_native.lock);
    assert(kova_native.count == 1 && strcmp(((struct kova_lookup *)kova_native.jobs[0]->data)->host, names[1]) == 0);
    assert(((struct kova_lookup *)kova_native.jobs[0]->data)->waiter != NULL);
    assert(kova_native.submitters.first != NULL && kova_native.submitters.first == kova_native.submitters.last && kova_native.submitters.first->waiter != NULL);
    kova_word_lock_drop(&kova_native.lock);
    struct kova_io_wait *wait = g.io_worker->parked;
    for (unsigned i = 0; i < 3; i++, wait = wait->next) assert(wait && wait->armed && wait->fiber && wait->count == 0);
    assert(wait == NULL);
    if (expiry) __atomic_store_n(&clock_advance, 120, __ATOMIC_RELAXED);
    else for (size_t i = 0; i < 3; i++) kova_os_stop_request(&stops[i], site);
    if (helper_claims_first) {
        release();
        // Don't give the stopped callers a turn until the helper itself has
        // removed the stopped queued lookup and offered its slot to the next.
        size_t count;
        do {
            kova_word_lock_take(&kova_native.lock);
            count = kova_native.count;
            kova_word_lock_drop(&kova_native.lock);
            if (count) sched_yield();
        } while (count);
    }
    const int wake = g.io_worker->wake.wakeup.os[0];
    kova_group_end(&g);
    for (size_t i = 0; i < 3; i++)
        assert(answers[i] == (helper_claims_first && i == 2 ? KOVA_NET_UNKNOWN_HOST : expiry ? KOVA_TIMED_OUT : KOVA_CANCELLED));
    assert(kova_io_group == NULL && g.stop.waits == NULL);
    for (size_t i = 0; i < 3; i++) assert(stops[i].waits == NULL);
    kova_word_lock_take(&kova_native.lock);
    assert(kova_native.count == 0 && kova_native.submitters.first == NULL && kova_native.submitters.last == NULL);
    kova_word_lock_drop(&kova_native.lock);
    assert(fcntl(wake, F_GETFD) == -1 && errno == EBADF);
    const int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    assert(fd >= 0);
    if (fd != wake) assert(dup2(fd, wake) == wake);
    if (!helper_claims_first) {
        assert(published == 0 && freed == 0); // No queued/space dispatch, and did not join NSS.
        struct kova_group next;
        uint8_t answer = 0;
        open_group(&next);
        start_open(&next, "missing.fixture", NULL, &answer, false);
        // The next root must queue behind the abandoned call, not start another pool.
        kova_word_lock_take(&kova_native.lock);
        assert(workers == 1 && kova_native.count == 1);
        assert(next.io_worker->parked != NULL && ((struct kova_lookup *)kova_native.jobs[0]->data)->waiter != NULL);
        kova_word_lock_drop(&kova_native.lock);
        release();
        kova_group_end(&next);
        assert(answer == KOVA_NET_UNKNOWN_HOST);
        assert(kova_io_group == NULL && next.stop.waits == NULL);
    }
    await(&published, 2);
    await(&freed, 1);
    uint64_t value;
    assert(read(wake, &value, sizeof value) == -1 && errno == EAGAIN);
    assert(entered == 2);
    if (fd != wake) close(fd);
    close(wake);
}
#endif

int main(int argc, char **argv) {
    assert(argc == 2);
    scenario = argv[1];
    kova_start();
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (strcmp(scenario, "errors") == 0 || strcmp(scenario, "addresses") == 0) {
        struct kova_group g;
        open_group(&g);
        kova_spawn(&g, kova_alloc(sizeof(struct kova_task), site),
                   strcmp(scenario, "errors") == 0 ? errors_job : addresses, NULL, NULL, false, site);
        kova_group_end(&g);
    } else {
        stopped(strstr(scenario, "expire") != NULL, strstr(scenario, "claim") != NULL);
    }
#else
    (void)release;
    if (strcmp(scenario, "addresses") == 0) addresses(NULL);
    else errors();
#endif
    return 0;
}
