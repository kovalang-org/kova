// Exercise the runtime socket and HTTP watch entries with native descriptors.
#include "../static-runtime/layout.h"
#include <assert.h>

// Keep socket and stop lifetimes in the shared runtime.
ENTRY(os_net_listen);
ENTRY(os_net_port);
ENTRY(os_net_connect);
ENTRY(os_net_accept);
ENTRY(os_net_drop);
ENTRY(os_net_watch);
ENTRY(os_net_unwatch);
ENTRY(os_net_stale);
ENTRY(os_net_http_idle);
ENTRY(os_stop_new);
ENTRY(os_stop_requested);
ENTRY(os_stop_drop);
#define NET(name) rt_os_net_##name
#define STOP(name) rt_os_stop_##name

struct bytes { const uint8_t *items; size_t count; };
struct mut_bytes { uint8_t *items; size_t count; };
bool kova_native_os_net_redirect_address(const kova_string *, const char *);
int64_t kova_native_os_net_read(void *, void *, void *, const struct mut_bytes *, const char *);
uint8_t kova_native_os_net_write_ref(void *, void *, void *, const struct bytes *, const char *);
uint8_t kova_native_os_net_write_counted_ref(void *, void *, void *, const struct bytes *, size_t *, const char *);
uint8_t kova_native_os_net_write_unanswered_ref(void *, void *, void *, const struct bytes *, size_t *, const char *);
#define REDIRECT(a) kova_native_os_net_redirect_address(&(a), SITE)
#define READ(socket, stop, ptr, len) \
    kova_native_os_net_read(NULL, stop, socket, &(struct mut_bytes){ ptr, len }, SITE)
#define WRITE(socket, ptr, len) kova_native_os_net_write_ref(NULL, NULL, socket, &(struct bytes){ ptr, len }, SITE)
#define WRITE_OUT(name, socket, stop, b, sent) \
    kova_native_os_net_write_##name##_ref(NULL, stop, socket, &(struct bytes){ &b, 1 }, &sent, SITE)

int main(void) {
    void *listener = NULL, *client = NULL, *server = NULL;
    assert(NET(listen)(NULL, NULL, KOVA_STRING("127.0.0.1:0", 11), &listener, SITE) == 0);
    char address[32];
    const int n = snprintf(address, sizeof address, "127.0.0.1:%u", (unsigned)NET(port)(listener, SITE));
    assert(n > 0 && (size_t)n < sizeof address);
    const kova_string addr = KOVA_STRING(address, (size_t)n);
    const kova_string malformed = KOVA_STRING("[localhost]:80", 14);
    assert(REDIRECT(addr));
    assert(!REDIRECT(malformed));
    assert(NET(connect)(NULL, NULL, addr, &client, SITE) == 0);
    assert(NET(accept)(NULL, NULL, &listener, &server, SITE) == 0);
    NET(drop)(listener, 0, SITE);

    void *gone = STOP(new)(SITE);
    NET(watch)(NULL, server, gone, SITE);
    NET(unwatch)(server, SITE);
    NET(http_idle)(server, true, SITE);
    assert(!NET(stale)(NULL, server, SITE));
    NET(http_idle)(server, false, SITE);

    const uint8_t first = 'a', next = 'b';
    assert(WRITE(client, NULL, 0) == 0);
    size_t sent = 99;
    assert(WRITE_OUT(counted, client, NULL, first, sent) == 0 && sent == 1);
    sent = 99;
    assert(WRITE_OUT(unanswered, client, NULL, next, sent) == 0 && sent == 1);
    NET(drop)(client, 2, SITE);
    uint8_t got = 0;
    assert(READ(server, NULL, &got, 1) == 1 && got == first);
    assert(READ(server, NULL, &got, 1) == 1 && got == next);
    assert(READ(server, NULL, &got, 1) == 0 && got == next);
    assert(READ(server, NULL, &got, 0) == 0 && got == next);
    sent = 99;
    assert(WRITE_OUT(unanswered, server, NULL, next, sent) == 0 && sent == 0);
    assert(NET(stale)(NULL, server, SITE));
    // Re-register at EOF with a fresh stop. The watcher must deliver to the
    // active registration but not the one removed before the peer shut down.
    void *at_eof = STOP(new)(SITE);
    NET(watch)(NULL, server, at_eof, SITE);
    for (unsigned i = 0; i < 200 && !STOP(requested)(at_eof, SITE); ++i)
        nanosleep(&(struct timespec){.tv_nsec = 5000000}, NULL);
    assert(STOP(requested)(at_eof, SITE));
    assert(READ(server, at_eof, &got, 1) == -KOVA_CANCELLED && got == next);
    sent = 99;
    assert(WRITE_OUT(counted, server, at_eof, next, sent) == KOVA_CANCELLED && sent == 0);
    sent = 99;
    assert(WRITE_OUT(unanswered, server, at_eof, next, sent) == KOVA_CANCELLED && sent == 0);
    NET(unwatch)(server, SITE);
    assert(!STOP(requested)(gone, SITE));
    STOP(drop)(at_eof, SITE);
    STOP(drop)(gone, SITE);
    NET(drop)(client, 1, SITE);
    NET(drop)(server, 1, SITE);
    NET(drop)(server, 2, SITE);
    return 0;
}
