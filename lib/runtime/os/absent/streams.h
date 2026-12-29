// A system without open files, pipes or standard input (`os/sys.h`, "Subjects an OS may lack"): each is
// another failure, 4. Printing is apart (`print.h`).
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_SYS int64_t kova_real_file_read(const struct kova_stop *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) { return -4; }
KOVA_SYS uint8_t kova_real_read_exact_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, uint8_t *items, size_t count, const char *at) { return 4; }
KOVA_SYS uint8_t kova_real_write_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, const uint8_t *items, size_t count) { return 4; }
KOVA_SYS uint8_t kova_real_set_size(const struct kova_stop *stop, int32_t fd, uint64_t size) { return 4; }
KOVA_SYS uint8_t kova_real_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos) { return 4; }
KOVA_SYS bool kova_real_is_tty(int32_t fd) { return false; }
KOVA_SYS uint8_t kova_real_file_map(const struct kova_stop *stop, int32_t fd, struct kova_file_mapping *out) { return 4; }
KOVA_SYS void kova_real_file_unmap(const struct kova_native_bytes *bytes) {}
KOVA_SYS void kova_real_close(int32_t file) {}
KOVA_RT uint8_t kova_os_read_all(void *stop, int32_t *fd, uint8_t read_kind, size_t limit, kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_file_write_ref(void *stop, int32_t *fd, const struct kova_native_bytes *bytes, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_tty_write_ref(void *stop, int32_t fd, const struct kova_native_bytes *bytes, const char *at) { return 4; }

#pragma GCC diagnostic pop

// A system without files may still print to a console.
KOVA_SYS int64_t kova_sys_log(const uint8_t *items, size_t count, const struct kova_stop *stop, const char *at) {
    return kova_os_print_write((void *)stop, true, items, count, at) == 0 ? (int64_t)count : -1;
}
