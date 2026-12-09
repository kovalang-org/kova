// Runtime implementations of `std::os`'s `net_` functions. A socket is a heap-allocated
// `struct kova_sock` in the world it was opened in: on the real OS a file
// descriptor, non-blocking, whose every wait, for a connection, for bytes or for room, parks
// on the thread's one waiter beside the fd, the stop and its time (`kova_wait_fd`), and does
// its one thing or nothing; in a simulated world a socket of the world's network, in memory,
// whose waits are switch points of its turns.
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

#ifndef MSG_NOSIGNAL
// Start-up ignores `SIGPIPE`, so a write to a peer that has gone fails with `EPIPE` anyway.
#define MSG_NOSIGNAL 0
#endif

// The failures a socket's functions give, as `IoError.of` reads them.
#define KOVA_NET_OTHER 4
#define KOVA_NET_REFUSED 12
#define KOVA_NET_RESET 13
#define KOVA_NET_IN_USE 14
#define KOVA_NET_UNKNOWN_HOST 15

struct kova_sock {
    // The world it was opened in: NULL for the real OS's.
    struct kova_world *world;
    // The parts still held, each let go by `os::net_drop`: 1 for a listener, 2 for a
    // connection, its half that reads and its half that writes, which two tasks may hold.
    int parts;
    bool listener;
    // A listener's port.
    uint16_t port;
    // On the real OS, its file descriptor.
    int fd;
#ifdef KOVA_INTERNAL_IO_EPOLL
    // Active parks on any worker, for the final-close invariant. The parts
    // (not this count or an fd number) keep the socket alive.
    unsigned io_waits;
#endif
    // In a simulated world: a listener's host, as it was opened, and the server's ends of the
    // connections opened to it that it hasn't accepted, in the order they came.
    kova_string host;
    struct kova_sock **pending;
    size_t pending_count;
    size_t pending_capacity;
    // A connection's other end, the bytes it wrote that this end hasn't read, from `in_pos`,
    // and whether it ended them, its half that writes dropped; whether this end's half that
    // reads is still held.
    struct kova_sock *peer;
    struct kova_bytes in;
    size_t in_pos;
    bool in_ended;
    // The active HTTP handler's disconnect stop, registered in this world's turn.
    struct kova_stop *sim_gone;
    bool reading;
    // Whether an idle http::Client pool owns this simulated connection.
    bool http_idle;
    // The tasks that wait on it, each woken by a change (`kova_sock_wake`).
    struct kova_turn **waiting;
    size_t waiting_count;
    size_t waiting_capacity;
};

// A socket's failure, `errno` `e`, as `IoError.of` reads it. An OS's own timeout, `ETIMEDOUT`,
// is `Reset`, a peer that stopped answering, not `TimedOut`, which says only that a time limit
// stopped the `io`.
static uint8_t kova_net_failure(int e) {
    switch (e) {
    case ECONNREFUSED:
        return KOVA_NET_REFUSED;
    case ECONNRESET:
    case ECONNABORTED:
    case EPIPE:
    case ETIMEDOUT:
    case ENOTCONN:
        return KOVA_NET_RESET;
    case EADDRINUSE:
        return KOVA_NET_IN_USE;
    case EACCES:
    case EPERM:
        return 6;
    default:
        return KOVA_NET_OTHER;
    }
}

// Panics unless socket `s` is used through an `io` of its world, `world`.
static void kova_sock_same_world(const struct kova_sock *s, const void *world, const char *at) {
    kova_same_world(s->world, world, s->listener ? "listener" : "connection", at);
}

// An address, `"host:port"`, a host of IPv6 in brackets, `"[::1]:80"`: the host into
// `host`, without its brackets, NUL-terminated, and the port into `*port`. False when it is
// malformed: no port, a port that isn't a number to 65535, an empty host, or one with a `:`
// outside brackets or a NUL.
static bool kova_net_address(kova_string a, char host[256], uint16_t *port) {
    size_t colon = a.len;
    while (colon > 0 && a.ptr[colon - 1] != ':') colon--;
    if (colon == 0) return false;
    colon--;
    const size_t digits = a.len - colon - 1;
    if (digits == 0 || digits > 5) return false;
    uint32_t p = 0;
    for (size_t i = colon + 1; i < a.len; i++) {
        if (a.ptr[i] < '0' || a.ptr[i] > '9') return false;
        p = p * 10 + (uint32_t)(a.ptr[i] - '0');
    }
    if (p > 65535) return false;
    const uint8_t *h = a.ptr;
    size_t n = colon;
    const bool bracketed = n >= 2 && h[0] == '[' && h[n - 1] == ']';
    if (bracketed) {
        h++;
        n -= 2;
    }
    if (n == 0 || n > 255) return false;
    for (size_t i = 0; i < n; i++) {
        if (h[i] == 0 || h[i] == '[' || h[i] == ']' || (h[i] == ':' && !bracketed)) return false;
    }
    memcpy(host, h, n);
    host[n] = 0;
    *port = (uint16_t)p;
    return true;
}

// Checks a redirect's socket address without a lookup. A bracketed host must be
// an IPv6 literal, not a name that the socket parser would strip the brackets from.
KOVA_RT_INLINE bool kova_native_os_net_redirect_address(const kova_string *a, const char *at) {
    (void)at;
    char host[256];
    uint16_t port;
    if (!kova_net_address(*a, host, &port)) return false;
    struct in6_addr v6;
    return a->ptr[0] != '[' || inet_pton(AF_INET6, host, &v6) == 1;
}

// A new socket of world `w`, of `parts` parts, a listener's or a connection's.
static struct kova_sock *kova_sock_new(struct kova_world *w, int fd, bool listener, const char *at) {
    struct kova_sock *s = kova_alloc(sizeof *s, at);
    *s = (struct kova_sock){0};
    s->world = w;
    s->fd = fd;
    s->listener = listener;
    s->parts = listener ? 1 : 2;
    s->reading = !listener;
    return s;
}

// The real OS.

// An owned name lookup. Only the caller binds/connects; `getaddrinfo` itself can't
// be stopped. The refs, result and waiter share an interlock. The last holder frees
// the job and any result the caller didn't take.
struct kova_lookup {
    struct kova_word_lock lock;
    char host[256];
    char service[8];
    int flags;
    int refs;
    bool done;
    int err;
    int native_errno;
    struct addrinfo *found;
    // Cleared under the interlock before the caller can return.
    struct kova_waiter *waiter;
};

static struct kova_lookup *kova_lookup_new(const char *host, const char *service, int flags, const char *at) {
    struct kova_lookup *l = kova_alloc(sizeof *l, at);
    *l = (struct kova_lookup){.flags = flags, .refs = 2};
    memcpy(l->host, host, strlen(host) + 1);
    memcpy(l->service, service, strlen(service) + 1);
    return l;
}

static void kova_lookup_free(struct kova_lookup *l) {
    if (l->found != NULL) freeaddrinfo(l->found);
    free(l);
}

// Lets go of `l`, under the interlock, which it unlocks: the last frees it.
static void kova_lookup_release(struct kova_lookup *l, struct kova_word_lock *lock) {
    const bool last = --l->refs == 0;
    kova_word_lock_drop(lock);
    if (last) kova_lookup_free(l);
}

static void kova_lookup_run(struct kova_lookup *l, struct kova_word_lock *lock) {
    struct addrinfo hints = {0};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = l->flags;
    struct addrinfo *found = NULL;
    kova_stack_start();
    kova_in_dns_lookup = 1;
    const int err = getaddrinfo(l->host, l->service, &hints, &found);
    const int native_errno = errno;
    kova_in_dns_lookup = 0;
    kova_word_lock_take(lock);
    l->done = true;
    l->err = err;
    l->native_errno = native_errno;
    l->found = err == 0 ? found : NULL;
    if (l->waiter != NULL) kova_notify(l->waiter);
    kova_lookup_release(l, lock);
}

static void kova_lookup_main(void *p) {
    struct kova_lookup *l = p;
    kova_lookup_run(l, &l->lock);
}

// `getaddrinfo`'s failure as the socket's: a name no lookup knows is `UnknownHost`.
static uint8_t kova_lookup_failure(int err, int native_errno) {
    switch (err) {
    case EAI_NONAME:
#if defined(EAI_NODATA) && EAI_NODATA != EAI_NONAME
    case EAI_NODATA:
#endif
        return KOVA_NET_UNKNOWN_HOST;
    case EAI_SYSTEM:
        return kova_net_failure(native_errno);
    default:
        return KOVA_NET_OTHER;
    }
}

// The waiter is gone. Take a completed result only if the caller still wants it.
static uint8_t kova_lookup_finish(struct kova_lookup *l, struct kova_word_lock *lock, int stopped, struct addrinfo **found) {
    if (stopped != 0) {
#ifdef KOVA_CHECKED_HEAP
        if (l->refs > 1) kova_heap_keep_lookup(l);
#endif
        kova_lookup_release(l, lock);
        return (uint8_t)stopped;
    }
    const int err = l->err;
    const int native_errno = l->native_errno;
    *found = l->found;
    l->found = NULL;
    kova_lookup_release(l, lock);
    return err == 0 ? 0 : kova_lookup_failure(err, native_errno);
}

static uint8_t kova_lookup_threaded(const char *host, const char *service, int flags, const struct kova_stop *stop, struct addrinfo **found, const char *at) {
    struct kova_lookup *l = kova_lookup_new(host, service, flags, at);
    kova_thread_go(kova_lookup_main, l, at);
    struct kova_waiter *me = kova_waiter_mine(at);
    int r = kova_wait_begin(me, stop);
    kova_word_lock_take(&l->lock);
    while (!l->done && r == 0) {
        l->waiter = me;
        kova_word_lock_drop(&l->lock);
        kova_park(me, kova_stop_until(stop));
        r = kova_stop_reason(stop);
        kova_word_lock_take(&l->lock);
        l->waiter = NULL;
    }
    kova_wait_end(me);
    return kova_lookup_finish(l, &l->lock, r, found);
}

#ifdef KOVA_INTERNAL_IO_EPOLL
static void kova_lookup_detached(void *data) {
    kova_lookup_run(data, &kova_native.lock);
}

static uint8_t kova_lookup_epoll(const char *host, const char *service, int flags, const struct kova_stop *stop, struct addrinfo **found, const char *at) {
    struct kova_io_job job = {.run = kova_lookup_detached, .stop = stop, .detached = true};
    kova_word_lock_take(&kova_native.lock);
    const uint8_t stopped = kova_io_submit(&job, at);
    if (stopped != 0) {
        kova_word_lock_drop(&kova_native.lock);
        return stopped;
    }
    // Don't stage owned copies among admission waiters. The helper can't
    // claim the queue record until we publish its heap payload under the lock.
    struct kova_lookup *l = kova_lookup_new(host, service, flags, at);
    job.data = l;
    while (!l->done && kova_stop_reason(stop) == 0)
        kova_io_park_notified(&kova_native.lock, &l->waiter, stop, at);
    if (!job.claimed) {
        kova_io_withdraw(&job);
        l->refs--; // The unused helper ref is still ours.
    }
    return kova_lookup_finish(l, &kova_native.lock, kova_stop_reason(stop), found);
}
#endif

// The addresses of `host` and `port`, into `*found`, for a listener when `passive`, and 0,
// or the failure, or the reason `stop` stopped with while a name was looked up. An address
// written as numbers is read here; a name is looked up on a native helper.
static uint8_t kova_net_resolve(const char *host, uint16_t port, bool passive, const struct kova_stop *stop, struct addrinfo **found, const char *at) {
    char service[8];
    snprintf(service, sizeof service, "%u", (unsigned)port);
    struct addrinfo hints = {0};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    const int flags = AI_NUMERICSERV | (passive ? AI_PASSIVE : 0);
    hints.ai_flags = flags | AI_NUMERICHOST;
    const int numeric = getaddrinfo(host, service, &hints, found);
    if (numeric == 0) return 0;
    if (numeric != EAI_NONAME) return kova_lookup_failure(numeric, errno);
#ifdef KOVA_INTERNAL_IO_EPOLL
    if (kova_io_group != NULL) return kova_lookup_epoll(host, service, flags, stop, found, at);
#endif
    return kova_lookup_threaded(host, service, flags, stop, found, at);
}

// A socket of `family`, non-blocking and closed on `exec`, or -1.
static int kova_net_socket(int family) {
#ifdef SOCK_NONBLOCK
    return socket(family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
#else
    const int fd = socket(family, SOCK_STREAM, 0);
    if (fd >= 0) {
        fcntl(fd, F_SETFL, O_NONBLOCK);
        fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
        // Without `MSG_NOSIGNAL`, the socket's own: a write to a peer that has gone fails with
        // `EPIPE`, not `SIGPIPE`, even in a host of a library that doesn't ignore it.
        const int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    }
    return fd;
#endif
}

// Only the real TCP waits use the opt-in dispatcher. Both backends return a
// hint to retry the same nonblocking syscall, unless the capability stopped.
KOVA_FN int kova_net_wait(struct kova_sock *s, int fd, short events, const struct kova_stop *stop, const char *at) {
#ifdef KOVA_INTERNAL_IO_EPOLL
    uint32_t interests = 0;
    if (events & POLLIN) interests |= EPOLLIN;
    if (events & POLLOUT) interests |= EPOLLOUT;
#ifdef POLLRDHUP
    if (events & POLLRDHUP) interests |= EPOLLRDHUP;
#endif
    if (kova_io_park(fd, interests, s != NULL ? &s->io_waits : NULL, stop, at)) return kova_stop_reason(stop);
#else
    (void)s;
#endif
    return kova_wait_fd(fd, events, stop, at);
}

static uint8_t kova_sim_listen(struct kova_world *w, const struct kova_stop *stop, kova_string address, void **out, const char *at);
static uint8_t kova_sim_connect(struct kova_world *w, const struct kova_stop *stop, kova_string address, void **out, const char *at);
static uint8_t kova_sim_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at);
static int64_t kova_sim_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at);
static uint8_t kova_sim_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, const char *at);
static uint8_t kova_sim_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at);
static void kova_sim_sock_drop(struct kova_sock *s, uint8_t part, const char *at);

// `os::net_listen(world, stop, address, mut socket)`: a listener at the first address the
// host has that a socket binds, its IPv4 ones first, as Go's (so `localhost` is `127.0.0.1`,
// as on a simulated world, where `::1` comes first), with `SO_REUSEADDR`, as Go's and
// Rust's listeners.
__attribute__((unused)) KOVA_RT uint8_t kova_native_os_net_listen(void *world, void *stop, const kova_string *address, void **out, const char *at) {
    if (world != NULL) return kova_sim_listen(kova_sim_here(world, at), stop, *address, out, at);
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char host[256];
    uint16_t port;
    if (!kova_net_address(*address, host, &port)) return KOVA_NET_OTHER;
    struct addrinfo *found = NULL;
    const uint8_t r = kova_net_resolve(host, port, true, stop, &found, at);
    if (r != 0) return r;
    int fd = -1;
    int e = EADDRNOTAVAIL;
    for (int ipv4 = 1; ipv4 >= 0 && fd < 0; ipv4--) {
        for (const struct addrinfo *a = found; a != NULL && fd < 0; a = a->ai_next) {
            if ((a->ai_family == AF_INET) != ipv4) continue;
            fd = kova_net_socket(a->ai_family);
            if (fd < 0) {
                e = errno;
                continue;
            }
            const int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
#ifdef KOVA_INTERNAL_IO_EPOLL
            const int stopped_here = kova_io_group != NULL ? kova_stop_reason(stop) : 0;
            if (stopped_here != 0) {
                close(fd);
                freeaddrinfo(found);
                return (uint8_t)stopped_here;
            }
#endif
            if (bind(fd, a->ai_addr, a->ai_addrlen) == 0 && listen(fd, SOMAXCONN) == 0) break;
            e = errno;
            close(fd);
            fd = -1;
        }
    }
    freeaddrinfo(found);
    if (fd < 0) return kova_net_failure(e);
    struct sockaddr_storage bound;
    socklen_t len = sizeof bound;
    getsockname(fd, (struct sockaddr *)&bound, &len);
    struct kova_sock *s = kova_sock_new(NULL, fd, true, at);
    s->port = ntohs(bound.ss_family == AF_INET6 ? ((struct sockaddr_in6 *)&bound)->sin6_port : ((struct sockaddr_in *)&bound)->sin_port);
    *out = s;
    return 0;
}

// A connection of the real OS on `fd`, connected or accepted, with Nagle's algorithm off
// (`TCP_NODELAY`), as Go and curl have it: each write goes at once, where Nagle holds a small
// one back until the peer ACKs the last, which a peer with nothing to send delays (40 ms on
// Linux), as a TLS handshake's flights, or a stream's chunks, meet.
static struct kova_sock *kova_net_connection(int fd, const char *at) {
    const int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    return kova_sock_new(NULL, fd, false, at);
}

// `os::net_port(socket)`.
__attribute__((unused)) KOVA_RT uint16_t kova_os_net_port(void *socket, const char *at) {
    (void)at;
    return ((struct kova_sock *)socket)->port;
}

// `os::net_accept(world, stop, mut listener, mut socket)`.
__attribute__((unused)) KOVA_RT uint8_t kova_os_net_accept(void *world, void *stop, void **listener, void **out, const char *at) {
    struct kova_sock *l = *listener;
    kova_sock_same_world(l, world, at);
    if (world != NULL) return kova_sim_accept(l, stop, out, at);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        // Closed in a child's `exec` from the start, so a program another thread starts at
        // the same time never holds it (`process.h`).
        int fd = kova_sys_accept(l->fd);
        if (fd >= 0) {
            *out = kova_net_connection(fd, at);
#ifdef KOVA_INTERNAL_IO_EPOLL
            kova_io_after_accept(at);
#endif
            return 0;
        }
        if (errno == EINTR || errno == ECONNABORTED) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            kova_net_wait(l, l->fd, POLLIN, stop, at);
            continue;
        }
        return kova_net_failure(errno);
    }
}

// Whether connected socket `fd`'s own address is its peer's.
static bool kova_net_self(int fd) {
    struct sockaddr_storage mine, peer;
    socklen_t mine_len = sizeof mine, peer_len = sizeof peer;
    if (getsockname(fd, (struct sockaddr *)&mine, &mine_len) != 0 || getpeername(fd, (struct sockaddr *)&peer, &peer_len) != 0) return false;
    if (mine.ss_family != peer.ss_family) return false;
    if (mine.ss_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)&mine, *b = (const struct sockaddr_in *)&peer;
        return a->sin_port == b->sin_port && a->sin_addr.s_addr == b->sin_addr.s_addr;
    }
    if (mine.ss_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)&mine, *b = (const struct sockaddr_in6 *)&peer;
        return a->sin6_port == b->sin6_port && memcmp(&a->sin6_addr, &b->sin6_addr, sizeof a->sin6_addr) == 0;
    }
    return false;
}

// `os::net_connect(world, stop, address, mut socket)`: each address the host has in turn,
// until one connects; the last one's failure else.
__attribute__((unused)) KOVA_RT uint8_t kova_native_os_net_connect(void *world, void *stop, const kova_string *address, void **out, const char *at) {
    if (world != NULL) return kova_sim_connect(kova_sim_here(world, at), stop, *address, out, at);
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char host[256];
    uint16_t port;
    if (!kova_net_address(*address, host, &port)) return KOVA_NET_OTHER;
    struct addrinfo *found = NULL;
    const uint8_t r = kova_net_resolve(host, port, false, stop, &found, at);
    if (r != 0) return r;
    uint8_t failed = KOVA_NET_REFUSED;
    for (const struct addrinfo *a = found; a != NULL; a = a->ai_next) {
        const int fd = kova_net_socket(a->ai_family);
        if (fd < 0) {
            failed = kova_net_failure(errno);
            continue;
        }
#ifdef KOVA_INTERNAL_IO_EPOLL
        const int stopped_here = kova_io_group != NULL ? kova_stop_reason(stop) : 0;
        if (stopped_here != 0) {
            close(fd);
            freeaddrinfo(found);
            return (uint8_t)stopped_here;
        }
#endif
        int e = 0;
        if (connect(fd, a->ai_addr, a->ai_addrlen) != 0) e = errno;
        // In progress, a signal included: it goes on, and the fd is ready to write once it
        // is done, either way. Before publishing the socket, only this task
        // can use the fd, and its park retires before any retry or close.
        while (e == EINPROGRESS || e == EINTR) {
            const int s = kova_net_wait(NULL, fd, POLLOUT, stop, at);
            if (s != 0) {
                close(fd);
                freeaddrinfo(found);
                return (uint8_t)s;
            }
            struct pollfd p = {fd, POLLOUT, 0};
            if (poll(&p, 1, 0) <= 0) continue;
            socklen_t len = sizeof e;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &len) != 0) e = errno;
        }
        // A connect to a port of this machine that nothing listens at may be given that
        // port as its own and connect to itself (TCP's simultaneous open), as Go's `Dial`
        // checks: nothing listened there.
        if (e == 0 && kova_net_self(fd)) e = ECONNREFUSED;
        if (e == 0) {
            freeaddrinfo(found);
            *out = kova_net_connection(fd, at);
            return 0;
        }
        failed = kova_net_failure(e);
        close(fd);
    }
    freeaddrinfo(found);
    return failed;
}

// `os::net_read(world, stop, socket, mut buf)`.
__attribute__((unused)) KOVA_RT int64_t kova_native_os_net_read(void *world, void *stop, void *socket, const struct kova_native_mut_bytes *bytes, const char *at) {
    uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) return kova_sim_read(s, stop, items, count, at);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return -(int64_t)r;
        const ssize_t n = recv(s->fd, items, count, 0);
        if (n >= 0) return (int64_t)n;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            kova_net_wait(s, s->fd, POLLIN, stop, at);
            continue;
        }
        return -(int64_t)kova_net_failure(errno);
    }
}

// All of the bytes, a short write followed by the rest. A stop that ends a wait for room
// meanwhile leaves the bytes before it written, whose count `net_write_counted` gives.
__attribute__((unused)) KOVA_RT uint8_t kova_native_os_net_write_counted_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, size_t *sent, const char *at) {
    const uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    *sent = 0;
    if (world != NULL) {
        const uint8_t failed = kova_sim_write(s, stop, items, count, at);
        if (failed == 0) *sent = count;
        return failed;
    }
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        if (*sent == count) return 0;
        const ssize_t n = send(s->fd, items + *sent, count - *sent, MSG_NOSIGNAL);
        if (n >= 0) {
            *sent += (size_t)n;
            if (*sent == count) return 0;
            continue;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            kova_net_wait(s, s->fd, POLLOUT, stop, at);
            continue;
        }
        return kova_net_failure(errno);
    }
}

__attribute__((unused)) KOVA_RT uint8_t kova_native_os_net_write_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, const char *at) {
    size_t sent;
    return kova_native_os_net_write_counted_ref(world, stop, socket, bytes, &sent, at);
}

// Whether the peer of `fd` has been heard from: it sent a byte not yet read, ended its side,
// or went (`POLLHUP`, `POLLERR`, which `poll` gives unasked). It waits for nothing. A `poll`
// that fails heard nothing: a client that took it for an answer would stop sending and wait
// for one that never comes.
static bool kova_net_heard(int fd) {
#ifdef POLLRDHUP
    struct pollfd p = {fd, POLLIN | POLLRDHUP, 0};
#else
    struct pollfd p = {fd, POLLIN, 0};
#endif
    return poll(&p, 1, 0) > 0;
}

// `os::net_write_unanswered(world, stop, socket, bytes, mut sent)`: `net_write`'s loop, which
// looks for the peer before each `send` and waits for room or for the peer at once, so a peer
// that answers but neither reads nor closes ends the write.
__attribute__((unused)) KOVA_RT uint8_t kova_native_os_net_write_unanswered_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, size_t *sent, const char *at) {
    const uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    *sent = 0;
    if (world != NULL) return kova_sim_write_unanswered(s, stop, items, count, sent, at);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        if (*sent == count || kova_net_heard(s->fd)) return 0;
        const ssize_t n = send(s->fd, items + *sent, count - *sent, MSG_NOSIGNAL);
        if (n >= 0) {
            *sent += (size_t)n;
            continue;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
#ifdef POLLRDHUP
            kova_net_wait(s, s->fd, POLLOUT | POLLIN | POLLRDHUP, stop, at);
#else
            kova_net_wait(s, s->fd, POLLOUT | POLLIN, stop, at);
#endif
            continue;
        }
        return kova_net_failure(errno);
    }
}

// Watch only end-of-stream or errors, never readability (`kova_sys_hangup_watch`). The caller
// keeps the socket and its new, private `gone` stop alive until unwatch.
__attribute__((unused)) KOVA_RT void kova_os_net_watch(void *world, void *socket, void *gone, const char *at) {
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) {
        struct kova_world *w = kova_sim_mine(world, at);
        s->sim_gone = gone;
        if (s->in_ended) kova_stop_cancel(gone, KOVA_CANCELLED, w);
        return;
    }
    kova_sys_hangup_watch(s->fd, gone, at);
}

__attribute__((unused)) KOVA_RT void kova_os_net_unwatch(void *socket, const char *at) {
    struct kova_sock *s = socket;
    if (s->world != NULL) {
        kova_sim_mine(s->world, at);
        s->sim_gone = NULL;
        return;
    }
    kova_sys_hangup_unwatch(s->fd, at);
}

// `os::net_stale(world, socket)`: whether a connection kept idle can't take the next
// exchange: its peer has ended its side, gone, or sent bytes unasked. It waits for nothing.
__attribute__((unused)) KOVA_RT bool kova_os_net_stale(void *world, void *socket, const char *at) {
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) {
        kova_sim_here(s->world, at);
        return s->in_ended || s->in_pos < s->in.f_count || s->peer == NULL || s->peer->parts == 0;
    }
    return kova_net_heard(s->fd);
}

// Records pool ownership for the simulated world's open-socket diagnostic. This is
// bookkeeping, not a switch point (the client can hold its pool lock here).
__attribute__((unused)) KOVA_RT void kova_os_net_http_idle(void *socket, bool idle, const char *at) {
    struct kova_sock *s = socket;
    if (s->world == NULL) return;
    kova_sim_mine(s->world, at);
    s->http_idle = idle;
}

// `os::net_drop(socket, part)`: the half that writes ends the stream for the peer, `shutdown`;
// the last part closes the socket, on whichever thread lets it go.
__attribute__((unused)) KOVA_RT void kova_os_net_drop(void *socket, uint8_t part, const char *at) {
    struct kova_sock *s = socket;
    if (s->world != NULL) {
        kova_sim_sock_drop(s, part, at);
        return;
    }
    if (part == 2) shutdown(s->fd, SHUT_WR);
    if (__atomic_sub_fetch(&s->parts, 1, __ATOMIC_ACQ_REL) > 0) return;
#ifdef KOVA_INTERNAL_IO_EPOLL
    // Each parked read or write borrows a live part until its owner retires the
    // park. The last part can be dropped on any thread, including a native
    // one. Its acquire above observes retirement before another part's drop.
    if (__atomic_load_n(&s->io_waits, __ATOMIC_RELAXED) != 0)
        kova_panic("can't close a TCP socket with a live internal wait", at);
#endif
    close(s->fd);
    free(s);
}

// A simulated world's network (provisional): its sockets, which it frees with
// itself, and the names its listeners made exist. A listener opened at a name makes the name
// exist in the world; any other name is `UnknownHost`, `localhost` is `127.0.0.1`, and an
// address written as numbers needs no name. Connecting where no listener is is `Refused`. A
// connection's bytes wait in its peer's socket, with no limit, so a write never waits
// (provisional); a read waits for bytes, an accept for a connection, each a switch point,
// and a wait no task is left to end panics as a deadlock.
struct kova_sim_net {
    struct kova_sock **socks;
    size_t count;
    kova_string *hosts;
    size_t host_count;
};

// The world is dropped: each of its sockets must be closed by then, as its files must.
static void kova_sim_net_free(struct kova_world *w, const char *at) {
    struct kova_sim_net *n = w->net;
    for (size_t i = 0; i < n->count; i++) {
        const struct kova_sock *s = n->socks[i];
        if (s->parts == 0) continue;
        if (s->http_idle) {
            kova_panic("a testing::World is dropped while an http::Client still keeps a connection it opened: make the client after the world, or drop all handles to the client before the world", at);
        }
        char reason[320];
        snprintf(reason, sizeof reason, "a testing::World is dropped while a %s it opened is still open: open it through an `io` that outlives it, or let it go out of scope first", s->listener ? "listener" : "connection");
        kova_panic(reason, at);
    }
    for (size_t i = 0; i < n->count; i++) {
        struct kova_sock *s = n->socks[i];
        kova_drop_string(&s->host);
        free(s->pending);
        kova_bytes_free(s->in);
        free(s->waiting);
        free(s);
    }
    for (size_t i = 0; i < n->host_count; i++) kova_drop_string(&n->hosts[i]);
    free(n->socks);
    free(n->hosts);
    free(n);
    w->net = NULL;
}

// A new socket of world `w`'s network, made at the first.
static struct kova_sock *kova_sim_sock(struct kova_world *w, bool listener, const char *at) {
    struct kova_sim_net *n = w->net;
    if (n == NULL) {
        n = kova_alloc(sizeof *n, at);
        *n = (struct kova_sim_net){0};
        w->net = n;
    }
    struct kova_sock *s = kova_sock_new(w, -1, listener, at);
    n->socks = kova_resize(n->socks, n->count + 1, sizeof *n->socks, at);
    n->socks[n->count++] = s;
    return s;
}

// A host as the simulated network knows it: `localhost` is `127.0.0.1`.
static const char *kova_sim_host(const char *host) {
    return strcmp(host, "localhost") == 0 ? "127.0.0.1" : host;
}

// Whether `host` is an address written as numbers, IPv4 or IPv6, which needs no name.
static bool kova_sim_numeric(const char *host) {
    unsigned char addr[sizeof(struct in6_addr)];
    return inet_pton(AF_INET, host, addr) == 1 || inet_pton(AF_INET6, host, addr) == 1;
}

// Whether a listener at `host` is reached at `to`, each as the network knows it: the same,
// or a listener on every address, `0.0.0.0` or `::`.
static bool kova_sim_reaches(kova_string host, const char *to) {
    const kova_string any4 = KOVA_STRING("0.0.0.0", 7);
    const kova_string any6 = KOVA_STRING("::", 2);
    const kova_string t = {(const uint8_t *)to, strlen(to), 0};
    return kova_eq_string(host, t) || kova_eq_string(host, any4) || kova_eq_string(host, any6);
}

// The open listener of world `w` reached at `host` and `port`, or NULL.
static struct kova_sock *kova_sim_listener(struct kova_world *w, const char *host, uint16_t port) {
    const struct kova_sim_net *n = w->net;
    if (n == NULL) return NULL;
    for (size_t i = 0; i < n->count; i++) {
        struct kova_sock *s = n->socks[i];
        if (s->listener && s->parts > 0 && s->port == port && kova_sim_reaches(s->host, host)) return s;
    }
    return NULL;
}

// Whether the world knows `host`, a name: one a listener of it was opened at.
static bool kova_sim_known(const struct kova_world *w, const char *host) {
    const struct kova_sim_net *n = w->net;
    if (n == NULL) return false;
    const kova_string h = {(const uint8_t *)host, strlen(host), 0};
    for (size_t i = 0; i < n->host_count; i++) {
        if (kova_eq_string(n->hosts[i], h)) return true;
    }
    return false;
}

// Something changed on `s`: every task that waits on it checks again.
static void kova_sock_wake(struct kova_sock *s) {
    kova_sim_wake_all(s->waiting, &s->waiting_count);
}

// Waits on `s`, in its world, for a change or for `stop` to stop, and gives the stop's
// reason, else 0; `why` and `fix` phrase a deadlock. A world whose turns haven't begun has no
// other task to end the wait: only a time limit does, as its clock moves to it at once.
static int kova_sock_wait(struct kova_sock *s, const struct kova_stop *stop, const char *why, const char *fix, const char *at) {
    struct kova_world *w = s->world;
    if (w->turns == NULL) {
        kova_sim_wait_alone(w, stop, why, fix, at);
        return kova_stop_reason(stop);
    }
    struct kova_turn *me = kova_sim_me(w);
    kova_chan_keep((void ***)&s->waiting, &s->waiting_count, &s->waiting_capacity, me, at);
    kova_sim_wait(w, stop, why, fix, at);
    kova_sim_forget(s->waiting, &s->waiting_count, me);
    return kova_stop_reason(stop);
}

static uint8_t kova_sim_listen(struct kova_world *w, const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char written[256];
    uint16_t port;
    if (!kova_net_address(address, written, &port)) return KOVA_NET_OTHER;
    const char *host = kova_sim_host(written);
    if (port == 0) {
        // The first port from 49152, the first the system gives, that no listener reached at
        // the host has.
        uint32_t p = 49152;
        while (p <= 65535 && kova_sim_listener(w, host, (uint16_t)p) != NULL) p++;
        if (p > 65535) return KOVA_NET_IN_USE;
        port = (uint16_t)p;
    } else if (kova_sim_listener(w, host, port) != NULL) {
        return KOVA_NET_IN_USE;
    }
    struct kova_sock *s = kova_sim_sock(w, true, at);
    s->host = kova_clone_string((kova_string){(const uint8_t *)host, strlen(host), 0}, at);
    s->port = port;
    if (!kova_sim_numeric(host) && !kova_sim_known(w, host)) {
        struct kova_sim_net *n = w->net;
        n->hosts = kova_resize(n->hosts, n->host_count + 1, sizeof *n->hosts, at);
        n->hosts[n->host_count++] = kova_clone_string(s->host, at);
    }
    *out = s;
    return 0;
}

static uint8_t kova_sim_connect(struct kova_world *w, const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char written[256];
    uint16_t port;
    if (!kova_net_address(address, written, &port)) return KOVA_NET_OTHER;
    const char *host = kova_sim_host(written);
    if (!kova_sim_numeric(host) && !kova_sim_known(w, host)) return KOVA_NET_UNKNOWN_HOST;
    struct kova_sock *l = kova_sim_listener(w, host, port);
    if (l == NULL || port == 0) return KOVA_NET_REFUSED;
    struct kova_sock *c = kova_sim_sock(w, false, at);
    struct kova_sock *s = kova_sim_sock(w, false, at);
    c->peer = s;
    s->peer = c;
    kova_chan_keep((void ***)&l->pending, &l->pending_count, &l->pending_capacity, s, at);
    kova_sock_wake(l);
    *out = c;
    return 0;
}

static uint8_t kova_sim_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at) {
    kova_sim_here(l->world, at);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        if (l->pending_count > 0) {
            *out = l->pending[0];
            memmove(&l->pending[0], &l->pending[1], (l->pending_count - 1) * sizeof *l->pending);
            l->pending_count--;
            return 0;
        }
        kova_sock_wait(l, stop, "waits in `accept` for a connection that no task opens", "open a connection to the listener's address, `net::Connection.open(address, io)`, in a task that runs beside the accept, or accept through an `io` that stops, as `listener->accept(io.until(stop))`", at);
    }
}

static int64_t kova_sim_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at) {
    kova_sim_here(s->world, at);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return -(int64_t)r;
        if (s->in_pos < s->in.f_count) {
            const size_t left = s->in.f_count - s->in_pos;
            const size_t n = left < count ? left : count;
            memcpy(items, (const uint8_t *)s->in.f_items + s->in_pos, n);
            s->in_pos += n;
            if (s->in_pos == s->in.f_count) s->in_pos = s->in.f_count = 0;
            return (int64_t)n;
        }
        if (s->in_ended) return 0;
        kova_sock_wait(s, stop, "waits to read from a connection whose peer sends nothing", "send from the peer in a task that runs beside the read, or drop the peer's connection or its half that writes, so that the read gives null", at);
    }
}

// A write to the peer of `s`, after the switch point.
static uint8_t kova_sim_put(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count) {
    const int r = kova_stop_reason(stop);
    if (r != 0) return (uint8_t)r;
    // A peer that has closed is `Reset`; one that let go of only its half that reads takes
    // the bytes, unread, as a real socket's buffer does.
    struct kova_sock *p = s->peer;
    if (p->parts == 0) return KOVA_NET_RESET;
    if (!p->reading) return 0;
    kova_put(&p->in, items, count);
    kova_sock_wake(p);
    return 0;
}

static uint8_t kova_sim_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, const char *at) {
    kova_sim_here(s->world, at);
    return kova_sim_put(s, stop, items, count);
}

// A write never waits on a simulated world, so the peer is looked for once, after the switch
// point: bytes of its not yet read, its side ended, or its socket closed.
static uint8_t kova_sim_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) {
    kova_sim_here(s->world, at);
    const int r = kova_stop_reason(stop);
    if (r != 0) return (uint8_t)r;
    if (s->in_pos < s->in.f_count || s->in_ended || s->peer->parts == 0) return 0;
    const uint8_t failed = kova_sim_put(s, stop, items, count);
    if (failed == 0) *sent = count;
    return failed;
}

// A part of a simulated socket is let go, as `os::net_drop` says, with no switch point: a
// listener's drops the connections it never accepted, whose peers then read null and fail to
// write; a half that writes ends the stream for the peer.
static void kova_sim_let_go(struct kova_sock *s, uint8_t part) {
    s->parts--;
    if (part == 0) {
        for (size_t i = 0; i < s->pending_count; i++) {
            kova_sim_let_go(s->pending[i], 1);
            kova_sim_let_go(s->pending[i], 2);
        }
        s->pending_count = 0;
    } else if (part == 1) {
        s->reading = false;
    } else {
        struct kova_sock *p = s->peer;
        p->in_ended = true;
        if (p->sim_gone != NULL) kova_stop_cancel(p->sim_gone, KOVA_CANCELLED, p->world);
        kova_sock_wake(p);
    }
}

// `os::net_drop` on a simulated world: a switch point, as a file's close is, then the part
// is let go at once, so no task acts on the socket halfway.
static void kova_sim_sock_drop(struct kova_sock *s, uint8_t part, const char *at) {
    kova_sim_here(s->world, at);
    kova_sim_let_go(s, part);
}
