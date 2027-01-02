// The bodies of `std::os`'s `net_` functions. A socket is a heap-allocated
// `struct kova_sock` in the world it was opened in: on the real OS the system's
// (`kova_real_net_listen` and its like); in a simulated world a socket of the world's network, in memory,
// whose waits are switch points of its turns.

// The failures a socket's functions give, as `IoError.of` reads them.
#define KOVA_NET_OTHER 4
#define KOVA_NET_REFUSED 12
#define KOVA_NET_RESET 13
#define KOVA_NET_IN_USE 14
#define KOVA_NET_UNKNOWN_HOST 15
// Only net_connect: let a connection pool free a descriptor before reporting Other.
#define KOVA_NET_NO_DESCRIPTORS 255
// What `os::root_store` gives where the system keeps its trusted certificates in files (`std::os`).
#define KOVA_ROOTS_IN_FILES 255

struct kova_sock {
    // The world it was opened in: NULL for the real OS's.
    struct kova_world *world;
    // The parts still held, each let go by `os::net_drop`: 1 for a listener, 2 for a
    // connection, its half that reads and its half that writes, which two tasks may hold.
    int parts;
    bool listener;
    // A listener's port.
    uint16_t port;
    // On the real OS, its file descriptor, or the system's number of the socket.
    int fd;
#ifdef KOVA_TASKS_SUSPEND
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
    // What tells the active HTTP handler that its peer has gone. In a simulated world its stop, registered
    // in this world's turn; on the real OS what the system keeps for it.
    void *watch;
    // A persistent disconnect registration belongs to the socket, not
    // to any one handler. An event consumes its one shot.
    bool watch_seen, watch_registered, watch_fired;
    bool reading;
    // Whether an idle http::Client pool owns this simulated connection.
    bool http_idle;
    // The tasks that wait on it, each woken by a change (`kova_sock_wake`).
    struct kova_turn **waiting;
    size_t waiting_count;
    size_t waiting_capacity;
};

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

// Whether `s` is an IPv4 address written as numbers: four parts to 255, none with a zero before another
// digit. As Linux's `inet_pton` reads it, on every system: macOS's also takes such a zero, more
// than four digits in an IPv6 group where the first are zeros, and a zone after the address.
static bool kova_net_ipv4(const char *s) {
    // The part's number so far, -1 before its first digit.
    int n = -1;
    for (int part = 1;; s++) {
        if (*s >= '0' && *s <= '9') {
            if (n == 0) return false;
            n = (n < 0 ? 0 : n * 10) + (*s - '0');
            if (n > 255) return false;
        } else {
            if (n < 0 || *s != (part < 4 ? '.' : 0)) return false;
            if (*s == 0) return true;
            part++;
            n = -1;
        }
    }
}

// Whether `s` is an IPv6 address written as numbers: eight groups of one to four hexadecimal digits, one
// `::` in place of one or more of them, and the last two also as an IPv4 address. No zone.
static bool kova_net_ipv6(const char *s) {
    int groups = 0;
    bool gap = false;
    if (s[0] == ':' && s[1] == ':') {
        gap = true;
        s += 2;
        if (*s == 0) return true;
    }
    for (;;) {
        const char *group = s;
        while (s - group < 4 && ((*s >= '0' && *s <= '9') || (*s >= 'a' && *s <= 'f') || (*s >= 'A' && *s <= 'F'))) s++;
        if (s == group) return false;
        if (*s == '.') {
            if (!kova_net_ipv4(group)) return false;
            groups += 2;
            break;
        }
        groups++;
        if (*s == 0) break;
        if (*s++ != ':') return false;
        if (*s != ':') continue;
        if (gap) return false;
        gap = true;
        if (*++s == 0) break;
    }
    return gap ? groups < 8 : groups == 8;
}

// Checks a redirect's socket address without a lookup. A bracketed host must be
// an IPv6 literal, not a name that the socket parser would strip the brackets from.
// `std::http` has read the URL by the same rule before (`net::ip_bytes`), and refused any other host.
KOVA_RT bool kova_native_os_net_redirect_address(const kova_string *a, const char *at) {
    (void)at;
    char host[256];
    uint16_t port;
    if (!kova_net_address(*a, host, &port)) return false;
    return a->ptr[0] != '[' || kova_net_ipv6(host);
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

// What a system answers for the sockets of its real network (`os/sys.h`, "Subjects an OS may lack"): 0, or
// the failure, or the reason `stop` stopped with. No network: `KOVA_NET_OTHER` from the first two, so
// nothing asks the others.
//
// A listener at `address`, or a connection to it, from `kova_sock_new` with a NULL world, into `*out`.
KOVA_SYS uint8_t kova_real_net_listen(const struct kova_stop *stop, kova_string address, void **out, const char *at);
KOVA_SYS uint8_t kova_real_net_connect(const struct kova_stop *stop, kova_string address, void **out, const char *at);
// The next connection the listener `l` has, into `*out`.
KOVA_SYS uint8_t kova_real_net_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at);
// The next bytes, at least one, at `items`: how many, 0 at the end, or the failure, negative.
KOVA_SYS int64_t kova_real_net_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at);
// All `count` bytes, how many so far in `*sent`, which starts at 0. The second ends, with 0, once the peer
// is heard from.
KOVA_SYS uint8_t kova_real_net_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at);
KOVA_SYS uint8_t kova_real_net_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at);
// Whether the peer sent a byte not yet read, ended its side, or went, without waiting.
KOVA_SYS bool kova_real_net_heard(struct kova_sock *s);
// Cancels the stop `gone` once the peer ends its side or goes, until the unwatch.
KOVA_SYS void kova_real_net_watch(struct kova_sock *s, void *gone, const char *at);
KOVA_SYS void kova_real_net_unwatch(struct kova_sock *s, const char *at);
// Lets go of a part of the socket, on any thread: the half that writes ends the stream for the peer, and
// the last closes and frees it.
KOVA_SYS void kova_real_net_drop(struct kova_sock *s, uint8_t part, const char *at);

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
    return kova_net_ipv4(host) || kova_net_ipv6(host);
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
        if (p->watch != NULL) kova_stop_cancel(p->watch, KOVA_CANCELLED, p->world);
        kova_sock_wake(p);
    }
}

// `os::net_drop` on a simulated world: a switch point, as a file's close is, then the part
// is let go at once, so no task acts on the socket halfway.
static void kova_sim_sock_drop(struct kova_sock *s, uint8_t part, const char *at) {
    kova_sim_here(s->world, at);
    kova_sim_let_go(s, part);
}

// `os::net_listen(world, stop, address, mut socket)`: a listener.
KOVA_RT uint8_t kova_native_os_net_listen(void *world, void *stop, const kova_string *address, void **out, const char *at) {
    if (world != NULL) return kova_sim_listen(kova_sim_here(world, at), stop, *address, out, at);
    return kova_real_net_listen(stop, *address, out, at);
}

// `os::net_port(socket)`.
KOVA_RT uint16_t kova_os_net_port(void *socket, const char *at) {
    (void)at;
    return ((struct kova_sock *)socket)->port;
}

// `os::net_accept(world, stop, mut listener, mut socket)`.
KOVA_RT uint8_t kova_os_net_accept(void *world, void *stop, void **listener, void **out, const char *at) {
    struct kova_sock *l = *listener;
    kova_sock_same_world(l, world, at);
    if (world != NULL) return kova_sim_accept(l, stop, out, at);
    return kova_real_net_accept(l, stop, out, at);
}

// `os::net_connect(world, stop, address, mut socket)`: a connection.
KOVA_RT uint8_t kova_native_os_net_connect(void *world, void *stop, const kova_string *address, void **out, const char *at) {
    if (world != NULL) return kova_sim_connect(kova_sim_here(world, at), stop, *address, out, at);
    return kova_real_net_connect(stop, *address, out, at);
}

// `os::net_read(world, stop, socket, mut buf)`.
KOVA_RT int64_t kova_native_os_net_read(void *world, void *stop, void *socket, const struct kova_native_mut_bytes *bytes, const char *at) {
    uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) return kova_sim_read(s, stop, items, count, at);
    return kova_real_net_read(s, stop, items, count, at);
}

// All of the bytes, a short write followed by the rest. A stop that ends a wait for room
// meanwhile leaves the bytes before it written, whose count `net_write_counted` gives.
KOVA_RT uint8_t kova_native_os_net_write_counted_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, size_t *sent, const char *at) {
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
    return kova_real_net_write(s, stop, items, count, sent, at);
}

KOVA_RT uint8_t kova_native_os_net_write_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, const char *at) {
    size_t sent;
    return kova_native_os_net_write_counted_ref(world, stop, socket, bytes, &sent, at);
}

// `os::net_write_unanswered(world, stop, socket, bytes, mut sent)`: as `net_write_counted`, but it ends
// once the peer is heard from, so a peer that answers but neither reads nor closes ends the write.
KOVA_RT uint8_t kova_native_os_net_write_unanswered_ref(void *world, void *stop, void *socket, const struct kova_native_bytes *bytes, size_t *sent, const char *at) {
    const uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    *sent = 0;
    if (world != NULL) return kova_sim_write_unanswered(s, stop, items, count, sent, at);
    return kova_real_net_write_unanswered(s, stop, items, count, sent, at);
}

// Watch only end-of-stream or errors, never readability. The caller
// keeps the socket and its new, private `gone` stop alive until unwatch.
KOVA_RT void kova_os_net_watch(void *world, void *socket, void *gone, const char *at) {
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) {
        struct kova_world *w = kova_sim_mine(world, at);
        s->watch = gone;
        if (s->in_ended) kova_stop_cancel(gone, KOVA_CANCELLED, w);
        return;
    }
    kova_real_net_watch(s, gone, at);
}

KOVA_RT void kova_os_net_unwatch(void *socket, const char *at) {
    struct kova_sock *s = socket;
    if (s->world != NULL) {
        kova_sim_mine(s->world, at);
        s->watch = NULL;
        return;
    }
    kova_real_net_unwatch(s, at);
}

// `os::net_stale(world, socket)`: whether a connection kept idle can't take the next
// exchange: its peer has ended its side, gone, or sent bytes unasked. It waits for nothing.
KOVA_RT bool kova_os_net_stale(void *world, void *socket, const char *at) {
    struct kova_sock *s = socket;
    kova_sock_same_world(s, world, at);
    if (world != NULL) {
        kova_sim_here(s->world, at);
        return s->in_ended || s->in_pos < s->in.f_count || s->peer == NULL || s->peer->parts == 0;
    }
    return kova_real_net_heard(s);
}

// Records pool ownership for the simulated world's open-socket diagnostic. This is
// bookkeeping, not a switch point (the client can hold its pool lock here).
KOVA_RT void kova_os_net_http_idle(void *socket, bool idle, const char *at) {
    struct kova_sock *s = socket;
    if (s->world == NULL) return;
    kova_sim_mine(s->world, at);
    s->http_idle = idle;
}

// `os::net_drop(socket, part)`: the half that writes ends the stream for the peer, `shutdown`;
// the last part closes the socket, on whichever thread lets it go.
KOVA_RT void kova_os_net_drop(void *socket, uint8_t part, const char *at) {
    struct kova_sock *s = socket;
    if (s->world != NULL) {
        kova_sim_sock_drop(s, part, at);
        return;
    }
    kova_real_net_drop(s, part, at);
}
