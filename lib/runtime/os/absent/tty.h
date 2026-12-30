// A system without a terminal (`os/sys.h`, "Subjects an OS may lack").
#define KOVA_ABSENT_TTY 1
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_SYS void kova_tty_put_back(void) {}
KOVA_SYS uint8_t kova_real_tty_open(int32_t *out, const char *at) { return 5; }
KOVA_SYS uint8_t kova_real_tty_size(int32_t fd, uint16_t *columns, uint16_t *rows) { return 4; }
KOVA_SYS uint8_t kova_real_tty_read_line(const struct kova_stop *stop, int32_t fd, bool secret, size_t longest, kova_string *line, const char *at) { return 4; }
KOVA_SYS uint8_t kova_real_tty_raw(int32_t fd, int32_t *copy, void **mode, const char *at) { return 4; }
KOVA_SYS void kova_real_tty_put_back(int32_t fd, void *mode) {}
KOVA_SYS void kova_real_tty_close(int32_t fd) {}

#pragma GCC diagnostic pop
