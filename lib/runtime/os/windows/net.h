// The network of Windows (`core/net.h`), by Winsock. A socket never blocks: each call does its one thing or says that
// it would wait, and the wait, for a connection, for bytes or for room, is a poll of that one socket beside the stop
// and its time (`kova_net_wait`). So no buffer of the caller's is ever Windows' to write later, and the count of what
// was sent is exact, which Windows doesn't give for an overlapped send that is cancelled: it says 0, though the peer has
// a part.
//
// The poll is the one under Winsock's own `WSAPoll`, `IOCTL_AFD_POLL`, asked for as an overlapped call. Microsoft doesn't
// document it, but libuv, mio and wepoll live by it. The documented `ProcessSocketNotifications` keeps one registration
// a socket for the whole process: a task that reads and one that writes would take it from each other, unless a thread of
// the runtime's stood between them, at 1.7 times a round trip's time.
//
// `os/windows/roots.h` has the certificates that Windows trusts.
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <mswsock.h>

// A failure of Winsock's, `WSAGetLastError()`, or of a name's lookup, as `IoError.of` reads it. The system's own timeout
// is `Reset`, a peer that stopped answering, as everywhere: `TimedOut` says only that a time limit stopped the `io`.
static uint8_t kova_net_failure(int e) {
    switch (e) {
    case WSAECONNREFUSED:
        return KOVA_NET_REFUSED;
    case WSAECONNRESET:
    case WSAECONNABORTED: // a write to a peer that has gone
    case WSAENETRESET:
    case WSAETIMEDOUT:
    case WSAENOTCONN:
    case WSAESHUTDOWN:
        return KOVA_NET_RESET;
    case WSAEADDRINUSE:
        return KOVA_NET_IN_USE;
    case WSAEACCES:
        return 6;
    case WSAHOST_NOT_FOUND:
    case WSANO_DATA:
        return KOVA_NET_UNKNOWN_HOST;
    default:
        return KOVA_NET_OTHER;
    }
}

// Winsock runs while someone holds a count on it. A program takes one at its first use of the network and keeps it, as the
// first costs half a millisecond, which a program without sockets doesn't pay. A library has one for each socket and each
// lookup, and so leaves its host's count as it was.
static bool kova_net_hold(void) {
    WSADATA unused;
#ifndef KOVA_LIBRARY
    static uint32_t held;
    if (__atomic_load_n(&held, __ATOMIC_ACQUIRE) != 0) return true;
    // Threads that come first at once each take a count, which does no harm.
    if (WSAStartup(MAKEWORD(2, 2), &unused) != 0) return false;
    __atomic_store_n(&held, 1, __ATOMIC_RELEASE);
    return true;
#else
    return WSAStartup(MAKEWORD(2, 2), &unused) == 0;
#endif
}

static void kova_net_let_go(void) {
#ifdef KOVA_LIBRARY
    WSACleanup();
#endif
}

// A socket is a handle, so 32 bits of it count (`kova_handle`).
static SOCKET kova_net_of(int fd) {
    return (SOCKET)kova_handle(fd);
}

// ── The wait ────────────────────────────────────────────────────────────────────────────────
#define KOVA_AFD_POLL 0x00012024
enum {
    KOVA_AFD_RECEIVE = 0x1, KOVA_AFD_SEND = 0x4, KOVA_AFD_DISCONNECT = 0x8, KOVA_AFD_ABORT = 0x10,
    KOVA_AFD_ACCEPT = 0x80, KOVA_AFD_CONNECT_FAIL = 0x100,
};
#define KOVA_AFD_GONE (KOVA_AFD_DISCONNECT | KOVA_AFD_ABORT)

// A thread has one poll of a handle at a time: a second is taken for more of the first, which then ends for either's
// events, and the second never does. So the watch below, which a thread keeps as it reads, polls a handle of its own. A poll
// ends, with no event, as the thread that asked for it does.
struct kova_afd_poll {
    struct {
        LARGE_INTEGER timeout;
        ULONG count, exclusive;
        HANDLE socket;
        ULONG events;
        NTSTATUS status;
    } asked;
    IO_STATUS_BLOCK io;
    HANDLE socket, done;
};

// The socket itself, where a program put between Winsock and the system makes others of its own.
static HANDLE kova_afd_socket(int fd) {
    const SOCKET s = kova_net_of(fd);
    SOCKET base;
    DWORD size;
    return (HANDLE)(WSAIoctl(s, SIO_BASE_HANDLE, NULL, 0, &base, sizeof base, &size, NULL, NULL) == 0 ? base : s);
}

// Asks Windows to set the event `done`, once one of `events` holds of `socket`. False if Windows refuses; else
// `kova_afd_end` ends it.
static bool kova_afd_start(struct kova_afd_poll *p, HANDLE socket, ULONG events, HANDLE done) {
    *p = (struct kova_afd_poll){.asked = {.timeout.QuadPart = INT64_MAX, .count = 1, .socket = socket, .events = events}, .socket = socket, .done = done};
    const NTSTATUS made = NtDeviceIoControlFile(socket, done, NULL, NULL, &p->io, KOVA_AFD_POLL, &p->asked, sizeof p->asked, &p->asked, sizeof p->asked);
    if (NT_SUCCESS(made) && made != STATUS_PENDING) SetEvent(done); // over before the call returned
    return NT_SUCCESS(made);
}

// What a poll that is over saw, 0 for nothing.
static ULONG kova_afd_seen(const struct kova_afd_poll *p) {
    return p->io.Status == 0 && p->asked.count == 1 ? p->asked.events : 0;
}

// Ends the poll and gives the events it saw, 0 for none. Only then is `*p` the caller's again.
static ULONG kova_afd_end(struct kova_afd_poll *p) {
    if (WaitForSingleObject(p->done, 0) != WAIT_OBJECT_0) {
        (void)CancelIoEx(p->socket, (OVERLAPPED *)&p->io);
        (void)WaitForSingleObject(p->done, INFINITE);
    }
    return kova_afd_seen(p);
}

// Waits until one of `events` holds of the socket, or `stop` stops: which held, 0 for a hint to look again, or the failure,
// negative.
static int32_t kova_net_wait(int fd, ULONG events, const struct kova_stop *stop, const char *at) {
    const HANDLE done = kova_wait_event();
    struct kova_afd_poll poll;
    if (done == NULL || !kova_afd_start(&poll, kova_afd_socket(fd), events, done)) return -KOVA_NET_OTHER;
    kova_wait_on(&(struct kova_sys_ready){done}, 1, stop, at);
    const ULONG seen = kova_afd_end(&poll);
    // A poll that failed of itself would fail again at once, for as long as the caller looked again.
    return NT_SUCCESS(poll.io.Status) || (uint32_t)poll.io.Status == 0xc0000120 ? (int32_t)seen : -KOVA_NET_OTHER; // `STATUS_CANCELLED`
}

// ── Names ───────────────────────────────────────────────────────────────────────────────────
// Declared by Microsoft's headers, but not by mingw-w64's.
INT WSAAPI GetAddrInfoExCancel(LPHANDLE lookup);
INT WSAAPI GetAddrInfoExOverlappedResult(LPOVERLAPPED call);

// The addresses of `host`, for a listener when `passive`, into `*found`, and 0, or the failure, or the reason `stop`
// stopped with. An address written as numbers is read here. A name is looked up by Windows on a thread of its own, which
// ends the lookup within milliseconds when asked, whether or not a name server answers, so a stop waits for that end and
// nothing is written after it. Windows asks a name server for a name with characters beyond ASCII in the form the internet
// has for them, `xn--…`.
static uint8_t kova_net_resolve(const char *host, bool passive, const struct kova_stop *stop, ADDRINFOEXW **found, const char *at) {
    wchar_t name[256];
    if (!kova_wide(host, name, sizeof name / sizeof *name)) return KOVA_NET_UNKNOWN_HOST; // no UTF-8, so nobody's name
    ADDRINFOEXW hints = {.ai_flags = AI_NUMERICHOST, .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM};
    int e = GetAddrInfoExW(name, NULL, NS_ALL, NULL, &hints, found, NULL, NULL, NULL, NULL);
    if (e != WSAHOST_NOT_FOUND) return e == 0 ? 0 : kova_net_failure(e);
    hints.ai_flags = passive ? AI_PASSIVE : 0;
    OVERLAPPED call = {.hEvent = kova_wait_event()};
    HANDLE lookup = NULL;
    if (call.hEvent == NULL) return KOVA_NET_OTHER;
    ResetEvent(call.hEvent);
    int stopped = 0;
    e = GetAddrInfoExW(name, NULL, NS_ALL, NULL, &hints, found, NULL, &call, NULL, &lookup);
    if (e == WSA_IO_PENDING) {
        while (stopped == 0 && WaitForSingleObject(call.hEvent, 0) != WAIT_OBJECT_0)
            stopped = kova_wait_on(&(struct kova_sys_ready){call.hEvent}, 1, stop, at);
        if (stopped != 0) (void)GetAddrInfoExCancel(&lookup);
        (void)WaitForSingleObject(call.hEvent, INFINITE);
        e = GetAddrInfoExOverlappedResult(&call);
    }
    if (stopped == 0) return e == 0 ? 0 : kova_net_failure(e);
    if (e == 0) FreeAddrInfoExW(*found);
    return (uint8_t)stopped;
}

// `address` read and looked up: its port, and as `kova_net_resolve`. Where it gives 0, the caller frees `*found` and has
// a hold on Winsock.
static uint8_t kova_net_find(kova_string address, uint16_t *port, bool passive, const struct kova_stop *stop, ADDRINFOEXW **found, const char *at) {
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    char host[256];
    if (!kova_net_address(address, host, port) || !kova_net_hold()) return KOVA_NET_OTHER;
    const uint8_t failure = kova_net_resolve(host, passive, stop, found, at);
    if (failure != 0) kova_net_let_go();
    return failure;
}

// ── Sockets ─────────────────────────────────────────────────────────────────────────────────
// A socket for the address `a`, whose port it sets, that no child inherits, or -1.
static int kova_net_socket(const ADDRINFOEXW *a, uint16_t port) {
    SOCKET s = WSASocketW(a->ai_family, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == INVALID_SOCKET) return -1;
    ((struct sockaddr_in *)(void *)a->ai_addr)->sin_port = htons(port); // in the same place for IPv6
    const DWORD off = 0;
    // `::` takes IPv4's connections too, as on Linux and macOS.
    if (a->ai_family == AF_INET6) setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (const char *)&off, sizeof off);
    u_long on = 1;
    ioctlsocket(s, FIONBIO, &on);
    return (int)(intptr_t)s;
}

static void kova_net_close(int fd) {
    const int e = WSAGetLastError();
    closesocket(kova_net_of(fd));
    WSASetLastError(e);
}

// The most connections that wait for an `accept`. Windows' own `SOMAXCONN` keeps 200 and refuses the next at once, where
// Linux lets a client try again; asked for as a negative number it gives what it is asked for, up to this.
#define KOVA_NET_BACKLOG (-65535)

// Binds `fd` to `a` and listens. The port is this socket's alone: `SO_REUSEADDR`, which on Linux lets a server start again
// at the port it had, would here let any program take it over, and a server starts again without it.
static bool kova_net_bound(int fd, const ADDRINFOEXW *a) {
    const SOCKET s = kova_net_of(fd);
    const DWORD on = 1;
    return setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char *)&on, sizeof on) == 0 && bind(s, a->ai_addr, (int)a->ai_addrlen) == 0 && listen(s, KOVA_NET_BACKLOG) == 0;
}

// A listener at the first address the host has that a socket binds, its IPv4 ones first, as elsewhere: Windows gives
// `localhost` as `::1` first.
KOVA_SYS uint8_t kova_real_net_listen(const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    uint16_t port;
    ADDRINFOEXW *found = NULL;
    const uint8_t failure = kova_net_find(address, &port, true, stop, &found, at);
    if (failure != 0) return failure;
    int fd = -1, e = WSAEADDRNOTAVAIL;
    for (int ipv4 = 1; ipv4 >= 0 && fd < 0; ipv4--) {
        for (const ADDRINFOEXW *a = found; a != NULL && fd < 0; a = a->ai_next) {
            if ((a->ai_family == AF_INET) != ipv4) continue;
            fd = kova_net_socket(a, port);
            if (fd >= 0 && kova_net_bound(fd, a)) break;
            e = WSAGetLastError();
            if (fd >= 0) kova_net_close(fd);
            fd = -1;
        }
    }
    FreeAddrInfoExW(found);
    if (fd < 0) {
        kova_net_let_go();
        // No port needs a right here: Windows says `WSAEACCES` of one that another socket has for itself, at every address or
        // in the system, as port 80, or that is set aside.
        return e == WSAEACCES ? KOVA_NET_IN_USE : kova_net_failure(e);
    }
    struct sockaddr_storage bound = {0};
    int len = sizeof bound;
    getsockname(kova_net_of(fd), (struct sockaddr *)&bound, &len);
    struct kova_sock *s = kova_sock_new(NULL, fd, true, at);
    s->port = ntohs(((const struct sockaddr_in *)&bound)->sin_port);
    *out = s;
    return 0;
}

// A connection on `fd`, connected or accepted, with Nagle's algorithm off, as `os/posix/net.h` says why.
static struct kova_sock *kova_net_connection(int fd, const char *at) {
    const DWORD on = 1;
    setsockopt(kova_net_of(fd), IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
    return kova_sock_new(NULL, fd, false, at);
}

KOVA_SYS uint8_t kova_real_net_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at) {
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        // It is as the listener is: it doesn't block, and no child inherits it.
        const SOCKET s = accept(kova_net_of(l->fd), NULL, NULL);
        if (s != INVALID_SOCKET) {
            if (!kova_net_hold()) { // never fails where the listener has a hold
                closesocket(s);
                return KOVA_NET_OTHER;
            }
            *out = kova_net_connection((int)(intptr_t)s, at);
            return 0;
        }
        const int e = WSAGetLastError();
        if (e == WSAECONNRESET || e == WSAECONNABORTED) continue; // a client that went before it was accepted
        if (e != WSAEWOULDBLOCK) return kova_net_failure(e);
        const int32_t seen = kova_net_wait(l->fd, KOVA_AFD_ACCEPT, stop, at);
        if (seen < 0) return (uint8_t)-seen;
    }
}

// `0.0.0.0` and `::`, at which a server listens, are this machine to a client on Linux and macOS. Windows refuses them.
static void kova_net_here(struct sockaddr *a) {
    struct in_addr *const four = &((struct sockaddr_in *)(void *)a)->sin_addr;
    struct in6_addr *const six = &((struct sockaddr_in6 *)(void *)a)->sin6_addr;
    if (a->sa_family == AF_INET && four->s_addr == 0) four->s_addr = __builtin_bswap32(INADDR_LOOPBACK);
    if (a->sa_family == AF_INET6 && IN6_IS_ADDR_UNSPECIFIED(six)) six->s6_addr[15] = 1;
}

static bool kova_net_loopback(const struct sockaddr *a) {
    if (a->sa_family == AF_INET) return *(const uint8_t *)&((const struct sockaddr_in *)(const void *)a)->sin_addr == 127;
    return a->sa_family == AF_INET6 && IN6_IS_ADDR_LOOPBACK(&((const struct sockaddr_in6 *)(const void *)a)->sin6_addr);
}

// Whether socket `s`, connected to `peer`, has that very address itself.
static bool kova_net_self(SOCKET s, const struct sockaddr *peer) {
    struct sockaddr_storage mine = {0};
    int len = sizeof mine;
    if (getsockname(s, (struct sockaddr *)&mine, &len) != 0) return false;
    // The port is in the same place for IPv6.
    if (((const struct sockaddr_in *)&mine)->sin_port != ((const struct sockaddr_in *)(const void *)peer)->sin_port) return false;
    if (mine.ss_family == AF_INET) return ((const struct sockaddr_in *)&mine)->sin_addr.s_addr == ((const struct sockaddr_in *)(const void *)peer)->sin_addr.s_addr;
    return memcmp(&((const struct sockaddr_in6 *)&mine)->sin6_addr, &((const struct sockaddr_in6 *)(const void *)peer)->sin6_addr, sizeof(struct in6_addr)) == 0;
}

#ifdef KOVA_TEST_NET
// The client test distinguishes Winsock's resource limits from other failures with the same IoError.
static _Thread_local int kova_net_connect_error, kova_net_so_error;
#endif

// Connects `fd` to `a`: 0, the failure, or the reason `stop` stopped with.
static uint8_t kova_net_to(int fd, const ADDRINFOEXW *a, const struct kova_stop *stop, const char *at) {
    const SOCKET s = kova_net_of(fd);
    if (kova_net_loopback(a->ai_addr)) {
        // Windows asks a port that refuses three times in two seconds, as if the refusal could be a mistake. This machine
        // means it.
        TCP_INITIAL_RTO_PARAMETERS once = {.Rtt = TCP_INITIAL_RTO_UNSPECIFIED_RTT, .MaxSynRetransmissions = TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS};
        DWORD size;
        (void)WSAIoctl(s, SIO_TCP_INITIAL_RTO, &once, sizeof once, NULL, 0, &size, NULL, NULL);
    }
    int e = connect(s, a->ai_addr, (int)a->ai_addrlen) == 0 ? 0 : WSAGetLastError();
#ifdef KOVA_TEST_NET
    kova_net_connect_error = e;
    kova_net_so_error = -1;
#endif
    if (e == WSAEWOULDBLOCK) {
        int32_t seen;
        do {
            seen = kova_net_wait(fd, KOVA_AFD_SEND | KOVA_AFD_CONNECT_FAIL | KOVA_AFD_ABORT, stop, at);
            const int stopped = kova_stop_reason(stop);
            if (stopped != 0) return (uint8_t)stopped;
        } while (seen == 0);
        if (seen < 0) return (uint8_t)-seen;
        // Asked only of one that failed: Winsock finishes a connect of its own accord a moment after the poll sees it, and
        // `SO_ERROR` and `getpeername` wait for that, often until the clock's next tick, 15 ms.
        const bool failed = (seen & KOVA_AFD_SEND) == 0;
        int size = sizeof e;
        e = 0;
        if (failed && getsockopt(s, SOL_SOCKET, SO_ERROR, (char *)&e, &size) != 0) return kova_net_failure(WSAGetLastError());
#ifdef KOVA_TEST_NET
        if (failed) kova_net_so_error = e;
#endif
        if (failed && e == 0) e = WSAECONNRESET;
    }
    // A connect to a port of this machine that nothing listens at may be given that port as its own and connect to itself.
    if (e == 0 && kova_net_self(s, a->ai_addr)) e = WSAECONNREFUSED;
    return e == 0 ? 0 : kova_net_failure(e);
}

// Each address the host has in turn, until one connects; the last one's failure else. `::1` goes last: `localhost` is both,
// a listener there is at `127.0.0.1` first, and to be refused takes some 10 ms here.
KOVA_SYS uint8_t kova_real_net_connect(const struct kova_stop *stop, kova_string address, void **out, const char *at) {
    uint16_t port;
    ADDRINFOEXW *found = NULL;
    uint8_t failure = kova_net_find(address, &port, false, stop, &found, at);
    if (failure != 0) return failure;
    failure = KOVA_NET_REFUSED;
    for (const ADDRINFOEXW *a = found; a != NULL; a = a->ai_next) kova_net_here(a->ai_addr);
    int fd = -1;
    for (int last = 0; last < 2 && fd < 0; last++) {
        for (const ADDRINFOEXW *a = found; a != NULL && fd < 0; a = a->ai_next) {
            if ((a->ai_family == AF_INET6 && kova_net_loopback(a->ai_addr)) != last) continue;
            fd = kova_net_socket(a, port);
            if (fd < 0 && WSAGetLastError() == WSAEMFILE) {
                failure = KOVA_NET_NO_DESCRIPTORS;
                goto done;
            }
            failure = fd < 0 ? kova_net_failure(WSAGetLastError()) : kova_net_to(fd, a, stop, at);
            if (fd < 0 || failure == 0) continue;
            kova_net_close(fd);
            fd = -1;
            if (kova_stop_reason(stop) != 0) goto done;
        }
    }
done:
    FreeAddrInfoExW(found);
    if (fd < 0) {
        kova_net_let_go();
        return failure;
    }
    *out = kova_net_connection(fd, at);
    return 0;
}

// ── Bytes ───────────────────────────────────────────────────────────────────────────────────
// Where a peer resets the connection, what it sent before and nobody has read is lost: the read fails with `Reset`, where
// Linux gives those bytes first.
KOVA_SYS int64_t kova_real_net_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at) {
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return -(int64_t)r;
        const int n = recv(kova_net_of(s->fd), (char *)items, count < INT_MAX ? (int)count : INT_MAX, 0);
        if (n >= 0) return n;
        const int e = WSAGetLastError();
        if (e != WSAEWOULDBLOCK) return -(int64_t)kova_net_failure(e);
        const int32_t seen = kova_net_wait(s->fd, KOVA_AFD_RECEIVE | KOVA_AFD_GONE, stop, at);
        if (seen < 0) return seen;
    }
}

// Whether the peer of `fd` has been heard from: it sent a byte not yet read, ended its side, or went. It waits for nothing.
// A look that fails for another reason heard nothing.
static bool kova_net_heard(int fd) {
    char c;
    return recv(kova_net_of(fd), &c, 1, MSG_PEEK) >= 0 || kova_net_failure(WSAGetLastError()) == KOVA_NET_RESET;
}

// The most one `send` is given. As long as Windows has any room for a socket it takes all of it, 64 MiB at once, into
// memory it can't page out: a slow peer would cost a server that much, and a stop would come too late. By 64 KiB it holds
// 128, and loopback is at its fastest.
#define KOVA_NET_SEND ((size_t)65536)

// All the bytes, or where `unanswered` as many as go before the peer is heard from.
static uint8_t kova_net_send(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, bool unanswered, const char *at) {
    const ULONG events = KOVA_AFD_SEND | KOVA_AFD_ABORT | (unanswered ? KOVA_AFD_RECEIVE | KOVA_AFD_DISCONNECT : 0);
    for (;;) {
        const int r = kova_stop_reason(stop);
        if (r != 0) return (uint8_t)r;
        if (*sent == count || (unanswered && kova_net_heard(s->fd))) return 0;
        const size_t left = count - *sent;
        const int n = send(kova_net_of(s->fd), (const char *)items + *sent, (int)(left < KOVA_NET_SEND ? left : KOVA_NET_SEND), 0);
        if (n >= 0) {
            *sent += (size_t)n;
            if (*sent == count) return 0;
            continue;
        }
        const int e = WSAGetLastError();
        if (e != WSAEWOULDBLOCK) return kova_net_failure(e);
        const int32_t seen = kova_net_wait(s->fd, events, stop, at);
        if (seen < 0) return (uint8_t)-seen;
    }
}

KOVA_SYS uint8_t kova_real_net_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) {
    return kova_net_send(s, stop, items, count, sent, false, at);
}

KOVA_SYS uint8_t kova_real_net_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) {
    return kova_net_send(s, stop, items, count, sent, true, at);
}

KOVA_SYS bool kova_real_net_heard(struct kova_sock *s) {
    return kova_net_heard(s->fd);
}

// ── A peer that goes ────────────────────────────────────────────────────────────────────────
// What tells a handler of `std::http` that its client is gone: a poll of the connection for its peer's end, which sees that
// behind unread bytes too. Windows' own pool of threads waits for it, so the runtime has no thread for this, and a library
// can have it. To start and end one takes over 11 us, so it is kept from one exchange to the next, until the connection
// closes; in a library only for the exchange, as the socket may outlive the call.
struct kova_net_watch {
    struct kova_word_lock lock;
    struct kova_stop *gone; // of the exchange under way, or NULL
    bool ended;
    TP_WAIT *wait;
    struct kova_afd_poll poll;
};

static void CALLBACK kova_net_ended(TP_CALLBACK_INSTANCE *instance, void *p, TP_WAIT *wait, TP_WAIT_RESULT result) {
    (void)instance, (void)wait, (void)result;
    struct kova_net_watch *w = p;
    kova_word_lock_take(&w->lock);
    w->ended = kova_afd_seen(&w->poll) != 0;
    // Under the lock, as after the unwatch the stop is no more.
    if (w->ended && w->gone != NULL) kova_stop_cancel(w->gone, KOVA_CANCELLED, NULL);
    kova_word_lock_drop(&w->lock);
}

static void kova_net_watch_drop(struct kova_sock *s) {
    struct kova_net_watch *w = s->watch;
    if (w == NULL) return;
    s->watch = NULL;
    SetThreadpoolWait(w->wait, NULL, NULL);
    (void)kova_afd_end(&w->poll);
    WaitForThreadpoolWaitCallbacks(w->wait, TRUE);
    CloseThreadpoolWait(w->wait);
    CloseHandle(w->poll.done);
    CloseHandle(w->poll.socket);
    free(w);
}

KOVA_SYS void kova_real_net_watch(struct kova_sock *s, void *gone, const char *at) {
    struct kova_net_watch *w = s->watch;
    // It is over with nothing seen if the thread that began it has ended.
    if (w != NULL && WaitForSingleObject(w->poll.done, 0) == WAIT_OBJECT_0 && kova_afd_seen(&w->poll) == 0) kova_net_watch_drop(s);
    if (s->watch == NULL) {
        w = kova_alloc(sizeof *w, at);
        *w = (struct kova_net_watch){.lock = KOVA_WORD_LOCK_INIT, .gone = gone, .wait = CreateThreadpoolWait(kova_net_ended, w, NULL)};
        const HANDLE done = CreateEventW(NULL, TRUE, FALSE, NULL), here = GetCurrentProcess();
        HANDLE socket;
        if (w->wait == NULL || done == NULL || !DuplicateHandle(here, kova_afd_socket(s->fd), here, &socket, 0, FALSE, DUPLICATE_SAME_ACCESS) ||
            !kova_afd_start(&w->poll, socket, KOVA_AFD_GONE, done))
            kova_panic("could not watch a socket for its peer's end", at);
        s->watch = w;
        SetThreadpoolWait(w->wait, done, NULL);
        return;
    }
    kova_word_lock_take(&w->lock);
    w->gone = gone;
    if (w->ended) kova_stop_cancel(w->gone, KOVA_CANCELLED, NULL);
    kova_word_lock_drop(&w->lock);
}

KOVA_SYS void kova_real_net_unwatch(struct kova_sock *s, const char *at) {
    (void)at;
    struct kova_net_watch *w = s->watch;
    kova_word_lock_take(&w->lock);
    w->gone = NULL;
    kova_word_lock_drop(&w->lock);
#ifdef KOVA_LIBRARY
    kova_net_watch_drop(s);
#endif
}

KOVA_SYS void kova_real_net_drop(struct kova_sock *s, uint8_t part, const char *at) {
    (void)at;
    if (part == 2) shutdown(kova_net_of(s->fd), SD_SEND);
    if (__atomic_sub_fetch(&s->parts, 1, __ATOMIC_ACQ_REL) > 0) return;
    kova_net_watch_drop(s);
    closesocket(kova_net_of(s->fd));
    kova_net_let_go();
    free(s);
}
