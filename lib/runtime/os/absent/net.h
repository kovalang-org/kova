// A system without a network (`os/sys.h`, "Subjects an OS may lack"). No socket is ever made, so nothing asks
// what comes after the first two; a connection would read as one its peer left.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_SYS uint8_t kova_real_net_listen(const struct kova_stop *stop, kova_string address, void **out, const char *at) { return KOVA_NET_OTHER; }
KOVA_SYS uint8_t kova_real_net_connect(const struct kova_stop *stop, kova_string address, void **out, const char *at) { return KOVA_NET_OTHER; }
KOVA_SYS uint8_t kova_real_net_accept(struct kova_sock *l, const struct kova_stop *stop, void **out, const char *at) { return KOVA_NET_OTHER; }
KOVA_SYS int64_t kova_real_net_read(struct kova_sock *s, const struct kova_stop *stop, uint8_t *items, size_t count, const char *at) { return -KOVA_NET_OTHER; }
KOVA_SYS uint8_t kova_real_net_write(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) { return KOVA_NET_OTHER; }
KOVA_SYS uint8_t kova_real_net_write_unanswered(struct kova_sock *s, const struct kova_stop *stop, const uint8_t *items, size_t count, size_t *sent, const char *at) { return KOVA_NET_OTHER; }
KOVA_SYS void kova_real_net_watch(struct kova_sock *s, void *gone, const char *at) {}
KOVA_SYS void kova_real_net_unwatch(struct kova_sock *s, const char *at) {}
KOVA_SYS bool kova_real_net_heard(struct kova_sock *s) { return true; }
KOVA_SYS void kova_real_net_drop(struct kova_sock *s, uint8_t part, const char *at) {}
// No store of certificates: `std::tls` looks for files.
KOVA_RT uint8_t kova_os_root_store(kova_string *out, const char *at) { return KOVA_ROOTS_IN_FILES; }
KOVA_RT bool kova_os_root_for(const struct kova_native_bytes *chain, kova_string *out, const char *at) { return false; }

#pragma GCC diagnostic pop
