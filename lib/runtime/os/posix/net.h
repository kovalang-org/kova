// The network of the real OS (`core/net.h`). A socket is a file
// descriptor, non-blocking, whose every wait, for a connection, for bytes or for room, parks
// on the thread's one waiter beside the fd, the stop and its time (`kova_wait_on`), and does
// its one thing or nothing.
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

#ifndef MSG_NOSIGNAL
// Start-up catches `SIGPIPE` with a handler that does nothing, so a write to a peer that has
// gone fails with `EPIPE` anyway.
#define MSG_NOSIGNAL 0
#endif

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
        if (l->refs > 1) kova_heap_job_block(l, true);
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
    int r = kova_stop_reason(stop);
    kova_word_lock_take(&l->lock);
    while (!l->done && r == 0) {
        kova_park_notified(&l->lock, &l->waiter, stop, at);
        r = kova_stop_reason(stop);
    }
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
    return kova_wait_on(&(struct kova_sys_ready){fd, events}, 1, stop, at);
}

// A listener at the first address the
// host has that a socket binds, its IPv4 ones first, as Go's (so `localhost` is `127.0.0.1`,
// as on a simulated world, where `::1` comes first), with `SO_REUSEADDR`, as Go's and
// Rust's listeners.
KOVA_SYS uint8_t kova_real_net_listen(const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char host[256];
    uint16_t port;
    if (!kova_net_address(address, host, &port)) return KOVA_NET_OTHER;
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

KOVA_SYS uint8_t kova_real_net_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at) {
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

// Each address the host has in turn, until one connects; the last one's failure else.
KOVA_SYS uint8_t kova_real_net_connect(const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char host[256];
    uint16_t port;
    if (!kova_net_address(address, host, &port)) return KOVA_NET_OTHER;
    struct addrinfo *found = NULL;
    const uint8_t r = kova_net_resolve(host, port, false, stop, &found, at);
    if (r != 0) return r;
    uint8_t failed = KOVA_NET_REFUSED;
    for (const struct addrinfo *a = found; a != NULL; a = a->ai_next) {
        const int fd = kova_net_socket(a->ai_family);
        if (fd < 0) {
            if (errno == EMFILE || errno == ENFILE) {
                failed = KOVA_NET_NO_DESCRIPTORS;
                break;
            }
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

KOVA_SYS int64_t kova_real_net_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at) {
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

KOVA_SYS uint8_t kova_real_net_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) {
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

// The loop of `kova_real_net_write`, which
// looks for the peer before each `send` and waits for room or for the peer at once.
KOVA_SYS uint8_t kova_real_net_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) {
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

KOVA_SYS void kova_real_net_watch(struct kova_sock *s, void *gone, const char *at) {
    kova_sys_hangup_watch(s->fd, gone, at);
}

KOVA_SYS void kova_real_net_unwatch(struct kova_sock *s, const char *at) {
    kova_sys_hangup_unwatch(s->fd, at);
}

KOVA_SYS bool kova_real_net_heard(struct kova_sock *s) {
    return kova_net_heard(s->fd);
}

KOVA_SYS void kova_real_net_drop(struct kova_sock *s, uint8_t part, const char *at) {
    (void)at;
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

#ifndef KOVA_SYS_ROOT_STORE
// Linux and macOS have the certificates they trust in a file, which `std::tls` reads.
KOVA_RT uint8_t kova_os_root_store(kova_string *out, const char *at) {
    (void)out, (void)at;
    return KOVA_ROOTS_IN_FILES;
}
#endif

#ifndef KOVA_SYS_ROOT_FOR
KOVA_RT bool kova_os_root_for(const struct kova_native_bytes *chain, kova_string *out, const char *at) {
    (void)chain, (void)out, (void)at;
    return false;
}
#endif
