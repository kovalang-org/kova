#include "layout.h"

ENTRY(native_os_net_listen);
ENTRY(os_net_port);
ENTRY(os_net_drop);

int main(void) {
    rt_start();
    void *listener = NULL;
    // This runtime path calls getaddrinfo with AI_NUMERICHOST, without DNS.
    if (rt_native_os_net_listen(NULL, NULL, &TEXT("127.0.0.1:0"), &listener, SITE) != 0) return 1;
    const uint16_t port = rt_os_net_port(listener, SITE);
    rt_os_net_drop(listener, 0, SITE);
    return port == 0;
}
