// Tests of what only Windows' network does (`os/windows/net.h`), part of the conformance suite (`KOVA_TEST_NET`): sockets under
// stops, ports, ends and resets, names, the watch of a peer, and the certificates Windows trusts.

static uint64_t since(uint64_t t) {
    return (kova_sys_monotonic() - t) / MS;
}

static int64_t net_get(void *s, struct kova_stop *stop, void *to, size_t count) {
    return kova_native_os_net_read(NULL, stop, s, &(const struct kova_native_mut_bytes){to, count}, here);
}

static uint8_t net_put(void *s, struct kova_stop *stop, const void *from, size_t count, size_t *sent) {
    return kova_native_os_net_write_counted_ref(NULL, stop, s, BYTES(from, count), sent, here);
}

// Both halves: the last closes it.
static void net_close(void *s) {
    kova_os_net_drop(s, 2, here);
    kova_os_net_drop(s, 1, here);
}

static uint8_t net_listen(const char *host, unsigned port, void **out) {
    char at[300];
    snprintf(at, sizeof at, "%s:%u", host, port);
    struct kova_stop stop = within(20000);
    return kova_native_os_net_listen(NULL, &stop, REF(text(at)), out, here);
}

static uint8_t net_dial(const char *host, unsigned port, void **out) {
    char at[300];
    snprintf(at, sizeof at, "%s:%u", host, port);
    struct kova_stop stop = within(20000);
    return kova_native_os_net_connect(NULL, &stop, REF(text(at)), out, here);
}

static SOCKET net_raw(const void *s) {
    return kova_net_of(((const struct kova_sock *)s)->fd);
}

// ── Two tasks on one socket, under stops ────────────────────────────────────────────────────
// Each direction has its bytes by their place in it, so one lost, doubled or out of place shows.
static uint8_t net_byte(size_t i) {
    return (uint8_t)(i * 31 + (i >> 9) * 7 + (i >> 17));
}

enum { NET_BYTES = 6 << 20 };

struct net_half {
    void *socket;
    uint32_t seed;
    int stops;
    // Published to the thread that stops the half's calls at any moment.
    struct kova_word_lock lock;
    void *stop;
};

static uint32_t net_random(uint32_t *x) {
    *x ^= *x << 13;
    *x ^= *x >> 17;
    return *x ^= *x << 5;
}

static void *net_stop_new(struct net_half *h) {
    void *stop = kova_os_stop_new(here);
    kova_word_lock_take(&h->lock);
    h->stop = stop;
    kova_word_lock_drop(&h->lock);
    return stop;
}

static void net_stop_drop(struct net_half *h, void *stop) {
    kova_word_lock_take(&h->lock);
    h->stop = NULL;
    kova_word_lock_drop(&h->lock);
    kova_os_stop_drop(stop, here);
}

static void *net_reader_main(void *p) {
    struct net_half *h = p;
    static _Thread_local uint8_t buf[70000];
    size_t got = 0;
    kova_stack_start();
    for (;;) {
        const size_t want = 1 + net_random(&h->seed) % (sizeof buf - 1);
        memset(buf, 0xee, 64);
        void *stop = net_stop_new(h);
        const int64_t n = net_get(h->socket, stop, buf, want);
        net_stop_drop(h, stop);
        if (n == 0) break;
        if (n < 0) {
            CHECK(n == -KOVA_CANCELLED);
            if (n != -KOVA_CANCELLED) break;
            h->stops++;
            // Nothing came into the buffer, nor comes later.
            if (h->stops % 16 == 0) kova_sys_yield();
            bool clean = true;
            for (size_t i = 0; i < 64 && i < want; i++) clean &= buf[i] == 0xee;
            CHECK(clean);
            continue;
        }
        bool right = (size_t)n <= want;
        for (size_t i = 0; right && i < (size_t)n; i++) right = buf[i] == net_byte(got + i);
        got += (size_t)n;
        if (right) continue;
        CHECK(right);
        break;
    }
    CHECK(got == NET_BYTES);
    kova_waiter_close();
    return NULL;
}

static void *net_writer_main(void *p) {
    struct net_half *h = p;
    static _Thread_local uint8_t buf[300000];
    size_t put = 0;
    kova_stack_start();
    while (put < NET_BYTES) {
        size_t n = 1 + net_random(&h->seed) % (sizeof buf - 1), sent = 0;
        if (n > NET_BYTES - put) n = NET_BYTES - put;
        for (size_t i = 0; i < n; i++) buf[i] = net_byte(put + i);
        void *stop = net_stop_new(h);
        const uint8_t e = net_put(h->socket, stop, buf, n, &sent);
        net_stop_drop(h, stop);
        CHECK(e == 0 ? sent == n : e == KOVA_CANCELLED && sent <= n);
        if (e != 0 && e != KOVA_CANCELLED) break;
        h->stops += e != 0;
        put += sent; // what was sent is known to the byte, stopped or not
    }
    kova_os_net_drop(h->socket, 2, here);
    kova_waiter_close();
    return NULL;
}

static uint32_t net_over;

static void *net_stopper_main(void *p) {
    struct net_half *halves = p;
    uint32_t seed = 77;
    while (__atomic_load_n(&net_over, __ATOMIC_ACQUIRE) == 0) {
        struct net_half *h = &halves[net_random(&seed) % 4];
        kova_word_lock_take(&h->lock);
        if (h->stop != NULL) kova_os_stop_request(h->stop, here);
        kova_word_lock_drop(&h->lock);
        for (uint32_t spin = net_random(&seed) % 4000; spin > 0; spin--) __atomic_signal_fence(__ATOMIC_SEQ_CST);
    }
    return NULL;
}

static void test_net_halves(void) {
    void *ends[2];
    net_pair(ends);
    struct net_half halves[4] = {{.socket = ends[0], .seed = 1}, {.socket = ends[1], .seed = 2}, {.socket = ends[0], .seed = 3}, {.socket = ends[1], .seed = 4}};
    pthread_t id[4], stopper;
    CHECK(pthread_create(&stopper, NULL, net_stopper_main, halves) == 0);
    for (int i = 0; i < 4; i++) CHECK(pthread_create(&id[i], NULL, i < 2 ? net_reader_main : net_writer_main, &halves[i]) == 0);
    for (int i = 0; i < 4; i++) CHECK(pthread_join(id[i], NULL) == 0);
    __atomic_store_n(&net_over, 1, __ATOMIC_RELEASE);
    CHECK(pthread_join(stopper, NULL) == 0);
    for (int i = 0; i < 4; i++) CHECK(halves[i].stops > 0);
    for (int i = 0; i < 2; i++) kova_os_net_drop(ends[i], 1, here);
}

// ── Accepts and connects under stops ────────────────────────────────────────────────────────
// Each connection that was made says its number, ends its half at once, and has the number back, inverted: so none is
// lost, taken twice, or given up by one side alone.
enum { NET_CLIENTS = 4, NET_MEETINGS = 300 };
static void *net_door;
static uint32_t net_met[NET_CLIENTS * NET_MEETINGS], net_doors_shut;

static struct kova_stop net_within_us(uint64_t us) {
    return (struct kova_stop){.until = kova_sys_monotonic() + us * 1000, .due = KOVA_TIMED_OUT};
}

static bool net_whole(void *s, uint32_t *n) {
    size_t got = 0;
    struct kova_stop late = within(20000);
    for (int64_t k; got < 4 && (k = net_get(s, &late, (uint8_t *)n + got, 4 - got)) > 0;) got += (size_t)k;
    return got == 4;
}

static void *net_client_main(void *p) {
    const uint32_t me = (uint32_t)(uintptr_t)p;
    uint32_t seed = me * 77 + 5;
    char at[32];
    snprintf(at, sizeof at, me % 2 == 0 ? "127.0.0.1:%u" : "[::1]:%u", (unsigned)kova_os_net_port(net_door, here));
    kova_stack_start();
    for (uint32_t i = 0; i < NET_MEETINGS; i++) {
        void *c;
        const unsigned us = i % 4 == 0 ? 20000000 : net_random(&seed) % 300;
        struct kova_stop stop = net_within_us(us);
        kova_net_connect_error = kova_net_so_error = -1;
        const uint8_t e = kova_native_os_net_connect(NULL, &stop, REF(text(at)), &c, here);
        // A burst can run Windows out of buffers at connect, or of local ports while earlier connections wait to expire.
        const bool buffers = e == KOVA_NET_OTHER && kova_net_connect_error == WSAENOBUFS;
        const bool ports = e == KOVA_NET_IN_USE && kova_net_so_error == WSAEADDRINUSE;
        const bool expected = e == 0 || e == KOVA_TIMED_OUT || buffers || ports;
        if (!expected) fprintf(stderr, "  connect %s (%u us): error %u, connect %d, SO_ERROR %d, stop %d\n",
                               at, us, e, kova_net_connect_error, kova_net_so_error, kova_stop_reason(&stop));
        CHECK(expected);
        if (e != 0) continue;
        const uint32_t number = me * NET_MEETINGS + i;
        uint32_t back = 0;
        size_t sent;
        CHECK(net_put(c, NULL, &number, 4, &sent) == 0);
        kova_os_net_drop(c, 2, here);
        CHECK(net_whole(c, &back) && back == ~number);
        CHECK(__atomic_load_n(&net_met[number], __ATOMIC_ACQUIRE) == 1);
        kova_os_net_drop(c, 1, here);
    }
    kova_waiter_close();
    return NULL;
}

static void *net_door_main(void *p) {
    uint32_t seed = (uint32_t)(uintptr_t)p + 3;
    kova_stack_start();
    while (__atomic_load_n(&net_doors_shut, __ATOMIC_ACQUIRE) == 0) {
        void *l = net_door, *c;
        struct kova_stop stop = net_within_us(net_random(&seed) % 300);
        const uint8_t e = kova_os_net_accept(NULL, &stop, &l, &c, here);
        CHECK(e == 0 || e == KOVA_TIMED_OUT);
        if (e != 0) continue;
        uint32_t number;
        size_t sent;
        // Nothing comes from a client whose connect was stopped as it was made.
        if (net_whole(c, &number)) {
            __atomic_add_fetch(&net_met[number], 1, __ATOMIC_RELEASE);
            number = ~number;
            CHECK(net_put(c, NULL, &number, 4, &sent) == 0);
        }
        net_close(c);
    }
    kova_waiter_close();
    return NULL;
}

static void test_net_meetings(void) {
    CHECK(net_listen("[::]", 0, &net_door) == 0);
    pthread_t clients[NET_CLIENTS], doors[2];
    for (uintptr_t i = 0; i < 2; i++) CHECK(pthread_create(&doors[i], NULL, net_door_main, (void *)i) == 0);
    for (uintptr_t i = 0; i < NET_CLIENTS; i++) CHECK(pthread_create(&clients[i], NULL, net_client_main, (void *)i) == 0);
    for (int i = 0; i < NET_CLIENTS; i++) CHECK(pthread_join(clients[i], NULL) == 0);
    __atomic_store_n(&net_doors_shut, 1, __ATOMIC_RELEASE);
    for (int i = 0; i < 2; i++) CHECK(pthread_join(doors[i], NULL) == 0);
    kova_os_net_drop(net_door, 0, here);
}

// ── What a stop ends ────────────────────────────────────────────────────────────────────────
static void test_net_stops(void) {
    void *l, *c, *ends[2];
    CHECK(net_listen("127.0.0.1", 0, &l) == 0);
    net_pair(ends);
    uint8_t byte = 7;
    static uint8_t much[8 << 20];
    for (int i = 0; i < 12; i++) {
        const uint64_t t = kova_sys_monotonic(), ms = i < 2 ? 30 : (uint64_t)i / 4;
        struct kova_stop stop = within(ms);
        CHECK(kova_os_net_accept(NULL, &stop, &l, &c, here) == KOVA_TIMED_OUT);
        stop = within(ms);
        CHECK(net_get(ends[0], &stop, &byte, 1) == -KOVA_TIMED_OUT && byte == 7);
        size_t sent;
        stop = within(ms);
        // Nobody reads: Windows takes a little, not all.
        CHECK(net_put(ends[0], &stop, much, sizeof much, &sent) == KOVA_TIMED_OUT && sent < sizeof much / 2);
        // An address nobody has: it waits for an answer, or is refused at once where the machine has no way there.
        stop = within(ms);
        const uint8_t e = kova_native_os_net_connect(NULL, &stop, REF(text("192.0.2.1:9")), &c, here);
        CHECK(e == KOVA_TIMED_OUT || e == KOVA_NET_OTHER);
        char name[64];
        snprintf(name, sizeof name, "kova-%llu-%d.example.com:80", (unsigned long long)t, i);
        stop = within(ms);
        const uint8_t looked = kova_native_os_net_connect(NULL, &stop, REF(text(name)), &c, here);
        CHECK(looked == KOVA_TIMED_OUT || looked == KOVA_NET_UNKNOWN_HOST || looked == KOVA_NET_OTHER);
        CHECK(since(t) < 5 * ms + 2000);
    }
    // One stopped before does nothing.
    struct kova_stop past = {.until = 1, .due = KOVA_TIMED_OUT};
    CHECK(net_get(ends[0], &past, &byte, 1) == -KOVA_TIMED_OUT && kova_native_os_net_listen(NULL, &past, REF(text("127.0.0.1:0")), &c, here) == KOVA_TIMED_OUT);
    net_close(ends[0]);
    net_close(ends[1]);
    kova_os_net_drop(l, 0, here);
}

// ── Ports ───────────────────────────────────────────────────────────────────────────────────
// Whether another program could have the port of `s` at `address`, asking for it with `option`, or with none, 0.
static bool net_taken(void *s, uint32_t address, int option) {
    const SOCKET other = WSASocketW(AF_INET, SOCK_STREAM, 0, NULL, 0, WSA_FLAG_OVERLAPPED);
    const DWORD on = 1;
    if (option != 0) CHECK(setsockopt(other, SOL_SOCKET, option, (const char *)&on, sizeof on) == 0);
    const struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(kova_os_net_port(s, here)), .sin_addr.s_addr = address};
    const bool taken = bind(other, (const struct sockaddr *)&a, sizeof a) == 0;
    closesocket(other);
    return taken;
}

static void test_net_ports(void) {
    void *l, *other, *c, *s;
    CHECK(net_listen("0.0.0.0", 0, &l) == 0);
    unsigned port = kova_os_net_port(l, here);
    CHECK(port != 0);
    // Nobody takes it, whatever it asks for.
    CHECK(!net_taken(l, 0, 0) && !net_taken(l, 0, SO_REUSEADDR) && !net_taken(l, 0, SO_EXCLUSIVEADDRUSE));
    CHECK(!net_taken(l, htonl(INADDR_LOOPBACK), 0) && !net_taken(l, htonl(INADDR_LOOPBACK), SO_REUSEADDR));
    CHECK(net_listen("0.0.0.0", port, &other) == KOVA_NET_IN_USE);
    CHECK(net_listen("127.0.0.1", port, &other) == KOVA_NET_IN_USE);
    // `localhost` is `::1` too, where the port is free.
    if (net_listen("localhost", port, &other) == 0) kova_os_net_drop(other, 0, here);
    kova_os_net_drop(l, 0, here);
    // A server starts again at its port, whichever side of its last connection ended it, or neither.
    for (int how = 0; how < 3; how++) {
        CHECK(net_listen("127.0.0.1", 0, &l) == 0);
        port = kova_os_net_port(l, here);
        CHECK(net_dial("127.0.0.1", port, &c) == 0 && kova_os_net_accept(NULL, NULL, &l, &s, here) == 0);
        if (how == 0) net_close(s);
        if (how == 1) net_close(c);
        kova_os_net_drop(l, 0, here);
        CHECK(net_listen("127.0.0.1", port, &l) == 0);
        if (how != 0) net_close(s);
        if (how != 1) net_close(c);
        kova_os_net_drop(l, 0, here);
    }
    // One at `::` has IPv4's connections too, and that port of both.
    CHECK(net_listen("[::]", 0, &l) == 0);
    port = kova_os_net_port(l, here);
    CHECK(net_dial("127.0.0.1", port, &c) == 0 && kova_os_net_accept(NULL, NULL, &l, &s, here) == 0);
    net_close(c);
    net_close(s);
    CHECK(net_dial("[::1]", port, &c) == 0 && kova_os_net_accept(NULL, NULL, &l, &s, here) == 0);
    net_close(c);
    net_close(s);
    CHECK(net_dial("[::]", port, &c) == 0 && kova_os_net_accept(NULL, NULL, &l, &s, here) == 0);
    net_close(c);
    net_close(s);
    CHECK(!net_taken(l, 0, SO_REUSEADDR));
    kova_os_net_drop(l, 0, here);
    // An address of another machine, and none at all.
    CHECK(net_listen("192.0.2.1", 0, &l) == KOVA_NET_OTHER && net_listen("127.0.0.1", 70000, &l) == KOVA_NET_OTHER);
}

static size_t net_counted;

static void *net_count_main(void *s) {
    static uint8_t buf[65536];
    net_counted = 0;
    pause_ms(50);
    for (int64_t n; (n = net_get(s, NULL, buf, sizeof buf)) > 0;) net_counted += (size_t)n;
    kova_waiter_close();
    return NULL;
}

static void *net_answer_main(void *s) {
    size_t sent;
    pause_ms(50);
    CHECK(net_put(s, NULL, "no", 2, &sent) == 0);
    return NULL;
}

// ── Ends ────────────────────────────────────────────────────────────────────────────────────
static void test_net_ends(void) {
    void *ends[2];
    uint8_t buf[8];
    size_t sent;
    // One direction ends, and the other goes on.
    net_pair(ends);
    CHECK(net_put(ends[0], NULL, "last", 4, &sent) == 0);
    kova_os_net_drop(ends[0], 2, here);
    CHECK(net_get(ends[1], NULL, buf, 8) == 4 && memcmp(buf, "last", 4) == 0 && net_get(ends[1], NULL, buf, 8) == 0 && net_get(ends[1], NULL, buf, 8) == 0);
    CHECK(net_put(ends[1], NULL, "more", 4, &sent) == 0 && net_get(ends[0], NULL, buf, 8) == 4);
    kova_os_net_drop(ends[0], 1, here);
    net_close(ends[1]);
    // What was written before a close arrives, much of it after the socket is gone here.
    static uint8_t much[3 << 20];
    net_pair(ends);
    pthread_t id;
    struct kova_stop later = within(10000);
    CHECK(pthread_create(&id, NULL, net_count_main, ends[1]) == 0);
    CHECK(net_put(ends[0], &later, much, sizeof much, &sent) == 0 && sent == sizeof much);
    net_close(ends[0]);
    CHECK(pthread_join(id, NULL) == 0);
    CHECK(net_counted == sizeof much);
    net_close(ends[1]);
    // A peer that breaks off, in a read and in a write; what it sent before and nobody read goes with it.
    net_pair(ends);
    const struct linger hard = {1, 0};
    CHECK(net_put(ends[0], NULL, "lost", 4, &sent) == 0);
    CHECK(setsockopt(net_raw(ends[0]), SOL_SOCKET, SO_LINGER, (const char *)&hard, sizeof hard) == 0);
    kova_os_net_drop(ends[0], 1, here);
    closesocket(net_raw(ends[0])); // without the end that a drop of the half that writes sends first
    pause_ms(50);
    CHECK(kova_os_net_stale(NULL, ends[1], here));
    CHECK(net_get(ends[1], NULL, buf, 8) == -KOVA_NET_RESET);
    CHECK(net_put(ends[1], NULL, "x", 1, &sent) == KOVA_NET_RESET && sent == 0);
    free(ends[0]);
    net_close(ends[1]);
    // One that closed: the first write is lost, and one after it fails; the process goes on.
    net_pair(ends);
    net_close(ends[0]);
    uint8_t e = 0;
    for (int i = 0; i < 500 && e == 0; i++) {
        e = net_put(ends[1], NULL, "x", 1, &sent);
        pause_ms(2);
    }
    CHECK(e == KOVA_NET_RESET);
    net_close(ends[1]);
    // A write that ends once the peer is heard from, before it and in the middle.
    net_pair(ends);
    later = within(10000);
    CHECK(pthread_create(&id, NULL, net_answer_main, ends[0]) == 0);
    CHECK(kova_native_os_net_write_unanswered_ref(NULL, &later, ends[1], BYTES(much, sizeof much), &sent, here) == 0 && sent < sizeof much);
    CHECK(pthread_join(id, NULL) == 0);
    const size_t before = sent;
    CHECK(kova_native_os_net_write_unanswered_ref(NULL, &later, ends[1], BYTES(much, 1), &sent, here) == 0 && sent == 0 && before > 0);
    CHECK(kova_os_net_stale(NULL, ends[0], here) && kova_os_net_stale(NULL, ends[1], here));
    net_close(ends[0]);
    net_close(ends[1]);
}

// ── Refusals and names ──────────────────────────────────────────────────────────────────────
static void test_net_refused(void) {
    void *l, *c;
    CHECK(net_listen("127.0.0.1", 0, &l) == 0);
    const unsigned port = kova_os_net_port(l, here);
    CHECK(net_dial("localhost", port, &c) == 0); // though Windows names `::1` first
    net_close(c);
    CHECK(net_dial("0.0.0.0", port, &c) == 0); // this machine, as on Linux and macOS
    net_close(c);
    kova_os_net_drop(l, 0, here);
    // Windows would take 2 s for each, and for both of `localhost` 4.
    const char *const hosts[] = {"127.0.0.1", "[::1]", "localhost", "127.1"};
    for (size_t i = 0; i < sizeof hosts / sizeof *hosts; i++) {
        const uint64_t t = kova_sys_monotonic();
        CHECK(net_dial(hosts[i], port, &c) == KOVA_NET_REFUSED);
        CHECK(since(t) < 1500);
    }
}

static void test_net_names(void) {
    void *c;
    char longest[256];
    memset(longest, 'a', sizeof longest - 1);
    longest[255] = 0;
    // No name in the world, by its last part; not UTF-8; half of a surrogate pair; a part past 63 bytes; an empty part.
    const char *const hosts[] = {"kova.invalid", "\xff", "a\xed\xa0\x80.invalid", longest, "a..invalid", "b\xc3\xbc" "cher.invalid"};
    for (size_t i = 0; i < sizeof hosts / sizeof *hosts; i++) {
        const uint8_t e = net_dial(hosts[i], 80, &c);
        // Without a name server Windows can't say that there is none.
        CHECK(e == KOVA_NET_UNKNOWN_HOST || (e == KOVA_NET_OTHER && i != 1));
    }
    static const struct {
        int e;
        uint8_t code;
    } failures_of[] = {
        {WSAECONNREFUSED, 12}, {WSAECONNRESET, 13}, {WSAECONNABORTED, 13}, {WSAETIMEDOUT, 13}, {WSAENOTCONN, 13}, {WSAESHUTDOWN, 13},
        {WSAEADDRINUSE, 14}, {WSAEACCES, 6}, {WSAHOST_NOT_FOUND, 15}, {WSANO_DATA, 15}, {WSATRY_AGAIN, 4}, {WSAEHOSTUNREACH, 4},
        {WSAENETUNREACH, 4}, {WSAEADDRNOTAVAIL, 4}, {WSAEMFILE, 4}, {WSAENOBUFS, 4},
    };
    for (size_t i = 0; i < sizeof failures_of / sizeof *failures_of; i++) CHECK(kova_net_failure(failures_of[i].e) == failures_of[i].code);
}

// ── Many ────────────────────────────────────────────────────────────────────────────────────
// More at once than Windows' own longest queue, with nobody there to accept them yet.
static void test_net_many(void) {
    enum { MANY = 1000 };
    static void *c[MANY], *s[MANY];
    void *l;
    CHECK(net_listen("127.0.0.1", 0, &l) == 0);
    const unsigned port = kova_os_net_port(l, here);
    int refused = 0;
    for (int i = 0; i < MANY; i++) refused += net_dial("127.0.0.1", port, &c[i]) != 0;
    CHECK(refused == 0);
    if (refused != 0) return;
    for (int i = 0; i < MANY; i++) CHECK(kova_os_net_accept(NULL, NULL, &l, &s[i], here) == 0);
    int wrong = 0;
    for (int i = 0; i < MANY; i++) {
        size_t sent;
        uint16_t got = 0;
        const uint16_t mine = (uint16_t)i;
        wrong += net_put(c[i], NULL, &mine, 2, &sent) != 0 || net_get(s[i], NULL, &got, 2) != 2 || got != mine;
    }
    CHECK(wrong == 0);
    // No child gets one.
    CHECK(cloexec(((struct kova_sock *)s[0])->fd) && cloexec(((struct kova_sock *)c[0])->fd) && cloexec(((struct kova_sock *)l)->fd));
    for (int i = 0; i < MANY; i++) {
        net_close(c[i]);
        net_close(s[i]);
    }
    kova_os_net_drop(l, 0, here);
}

// ── The watch, over the exchanges of one connection ─────────────────────────────────────────
static bool net_gone(void *stop) {
    for (int i = 0; i < 500 && !kova_os_stop_requested(stop, here); i++) pause_ms(2);
    return kova_os_stop_requested(stop, here);
}

static void *net_answers_main(void *s) {
    size_t sent;
    uint8_t byte;
    kova_stack_start();
    for (int i = 0; i < 50; i++) {
        pause_ms(2);
        CHECK(net_put(s, NULL, "x", 1, &sent) == 0 && net_get(s, NULL, &byte, 1) == 1);
    }
    kova_waiter_close();
    return NULL;
}

// Begins the watch of a socket and ends itself, and with it the poll.
static void *net_watch_main(void *s) {
    void *gone = kova_os_stop_new(here);
    kova_os_net_watch(NULL, s, gone, here);
    kova_os_net_unwatch(s, here);
    CHECK(!kova_os_stop_requested(gone, here));
    kova_os_stop_drop(gone, here);
    return NULL;
}

static void test_net_watch(void) {
    void *ends[2];
    // A read that waits, on the thread that has the watch, sees the bytes, and the watch doesn't take them for an end.
    net_pair(ends);
    pthread_t id;
    CHECK(pthread_create(&id, NULL, net_answers_main, ends[1]) == 0);
    for (int i = 0; i < 50; i++) {
        size_t put;
        uint8_t got;
        struct kova_stop soon = within(5000);
        void *stop = kova_os_stop_new(here);
        if (i % 2 == 0) kova_os_net_watch(NULL, ends[0], stop, here);
        CHECK(net_get(ends[0], &soon, &got, 1) == 1);
        CHECK(!kova_os_stop_requested(stop, here));
        if (i % 2 == 0) kova_os_net_unwatch(ends[0], here);
        kova_os_stop_drop(stop, here);
        CHECK(net_put(ends[0], NULL, "y", 1, &put) == 0);
    }
    CHECK(pthread_join(id, NULL) == 0);
    net_close(ends[0]);
    net_close(ends[1]);
    // A watch outlives the thread that began it.
    net_pair(ends);
    CHECK(pthread_create(&id, NULL, net_watch_main, ends[0]) == 0 && pthread_join(id, NULL) == 0);
    pause_ms(20);
    void *late = kova_os_stop_new(here);
    kova_os_net_watch(NULL, ends[0], late, here);
    pause_ms(20);
    CHECK(!kova_os_stop_requested(late, here));
    net_close(ends[1]);
    CHECK(net_gone(late));
    kova_os_net_unwatch(ends[0], here);
    kova_os_stop_drop(late, here);
    net_close(ends[0]);
    size_t sent;
    uint8_t byte;
    for (int how = 0; how < 3; how++) {
        net_pair(ends);
        for (int i = 0; i < 300; i++) {
            void *gone = kova_os_stop_new(here);
            kova_os_net_watch(NULL, ends[0], gone, here);
            if (i % 3 == 0) CHECK(net_put(ends[1], NULL, "x", 1, &sent) == 0 && net_get(ends[0], NULL, &byte, 1) == 1);
            CHECK(!kova_os_stop_requested(gone, here));
            kova_os_net_unwatch(ends[0], here);
            kova_os_stop_drop(gone, here);
        }
        if (how == 0) {
            // It ends between two exchanges: the next knows at once.
            net_close(ends[1]);
            pause_ms(50);
            void *gone = kova_os_stop_new(here);
            kova_os_net_watch(NULL, ends[0], gone, here);
            CHECK(kova_os_stop_requested(gone, here));
            kova_os_net_unwatch(ends[0], here);
            kova_os_stop_drop(gone, here);
        } else {
            // In one, behind bytes that nobody read, or by a reset, while another thread waits for the stop.
            void *gone = kova_os_stop_new(here);
            kova_os_net_watch(NULL, ends[0], gone, here);
            if (how == 1) CHECK(net_put(ends[1], NULL, "unread", 6, &sent) == 0);
            pause_ms(20);
            CHECK(!kova_os_stop_requested(gone, here));
            const struct linger hard = {1, 0};
            if (how == 2) CHECK(setsockopt(net_raw(ends[1]), SOL_SOCKET, SO_LINGER, (const char *)&hard, sizeof hard) == 0);
            net_close(ends[1]);
            CHECK(net_gone(gone));
            kova_os_net_unwatch(ends[0], here);
            kova_os_stop_drop(gone, here);
        }
        net_close(ends[0]);
    }
    // The end of a watch against the peer's end, at any moment of it.
    for (int i = 0; i < 300; i++) {
        net_pair(ends);
        void *gone = kova_os_stop_new(here);
        kova_os_net_watch(NULL, ends[0], gone, here);
        net_close(ends[1]);
        for (int spin = 0; spin < i * 50; spin++) __atomic_signal_fence(__ATOMIC_SEQ_CST);
        kova_os_net_unwatch(ends[0], here);
        const bool requested = kova_os_stop_requested(gone, here);
        net_close(ends[0]);
        CHECK(kova_os_stop_requested(gone, here) == requested);
        kova_os_stop_drop(gone, here);
    }
}

// Each socket gives back every handle it had.
static void test_net_handles(void) {
    void *ends[2];
    net_pair(ends);
    net_close(ends[0]);
    net_close(ends[1]);
    const int before = descriptors();
    for (int i = 0; i < 100; i++) {
        net_pair(ends);
        void *gone = kova_os_stop_new(here), *l;
        kova_os_net_watch(NULL, ends[0], gone, here);
        kova_os_net_unwatch(ends[0], here);
        kova_os_stop_drop(gone, here);
        net_close(ends[0]);
        net_close(ends[1]);
        CHECK(net_listen("127.0.0.1", 0, &l) == 0);
        kova_os_net_drop(l, 0, here);
    }
    CHECK(descriptors() < before + 50);
}

// ── Roots ───────────────────────────────────────────────────────────────────────────────────
// One certificate's DER after another's, each a root that Windows has.
static void test_net_roots(void) {
    kova_string all = {0};
    CHECK(kova_os_root_store(&all, here) == 0);
    size_t at = 0, n = 0;
    while (at + 4 <= all.len && all.ptr[at] == 0x30 && all.ptr[at + 1] == 0x82) {
        at += 4 + ((size_t)all.ptr[at + 2] << 8 | all.ptr[at + 3]);
        n++;
    }
    CHECK(at == all.len && n > 0);
    // A root that comes as a chain of itself is what Windows ends at.
    const size_t size = 4 + ((size_t)all.ptr[2] << 8 | all.ptr[3]);
    uint8_t chain[8192];
    CHECK(size + 2 <= sizeof chain);
    chain[0] = (uint8_t)(size >> 8), chain[1] = (uint8_t)size;
    memcpy(chain + 2, all.ptr, size);
    kova_string root = {0};
    CHECK(kova_os_root_for(BYTES(chain, size + 2), &root, here) && root.len == size && memcmp(root.ptr, all.ptr, size) == 0);
    kova_drop_string(&root);
    root = (kova_string){0};
    chain[2] = 0;
    CHECK(!kova_os_root_for(BYTES(chain, size + 2), &root, here) && root.ptr == NULL);
    CHECK(!kova_os_root_for(BYTES(chain, 0), &root, here) && root.ptr == NULL);
    kova_drop_string(&all);
}

#define NET_TESTS TEST(net_halves), TEST(net_meetings), TEST(net_stops), TEST(net_ports), TEST(net_ends), TEST(net_refused), TEST(net_names), TEST(net_many), TEST(net_watch), TEST(net_handles), TEST(net_roots),
