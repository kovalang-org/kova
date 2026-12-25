// The open files, pipes and standard streams of the real OS and of a simulated world, by their numbers:
// the bodies of `std::os`'s `read`, `read_exact_at`, `write_at`, `set_size`, `file_stat`, `is_tty`,
// `file_map` and `sim_set_stdin`. `os::read_all`, `file_write` and `print_write` are the real OS's alone.

// ptr::Mmap's private storage. Only the owner can supply the descriptor
// from which mapped_bytes writes the result slice.
struct kova_file_mapping {
    struct kova_native_bytes bytes;
    size_t *sim_refs;
};
_Static_assert(sizeof(struct kova_file_mapping) == 3 * sizeof(size_t), "Mmap storage");

// What a system answers for the real file `fd` (`os/sys.h`, "Subjects an OS may lack"): 0, or the
// failure, or the reason `stop` stopped with. No files: 4, another failure, where there is one.
//
// The next bytes, at most `count`, at `items`: how many, 0 at the end, or the failure, negative. It waits
// for them through `stop`, but not where `regular` says the open found a file on a disk.
KOVA_SYS int64_t kova_real_file_read(const struct kova_stop *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at);
// All `count` bytes from `offset`, neither past `INT64_MAX`; `KOVA_UNEXPECTED_EOF` where fewer are there.
KOVA_SYS uint8_t kova_real_read_exact_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, uint8_t *items, size_t count, const char *at);
KOVA_SYS uint8_t kova_real_write_at(const struct kova_stop *stop, int32_t fd, uint64_t offset, const uint8_t *items, size_t count);
KOVA_SYS uint8_t kova_real_set_size(const struct kova_stop *stop, int32_t fd, uint64_t size);
KOVA_SYS uint8_t kova_real_file_stat(int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos);
// Whether `fd` is a terminal; false for one that is closed. No terminal: false.
KOVA_SYS bool kova_real_is_tty(int32_t fd);
// The file's bytes as memory, into `out->bytes`; an empty file leaves `*out` as it is.
KOVA_SYS uint8_t kova_real_file_map(const struct kova_stop *stop, int32_t fd, struct kova_file_mapping *out);
// Gives back what `kova_real_file_map` gave, which isn't empty.
KOVA_SYS void kova_real_file_unmap(const struct kova_native_bytes *bytes);

// `os::read(world, stop, fd, regular, mut buf)`: the next bytes of the file, at most `count`,
// put at `items`, and how many, 0 at its end, or the failure, negative. The real OS's for `NULL`
// (`kova_real_file_read`), else the simulated world's file `fd` of the process whose task runs, a pipe's
// waited for through the stop too, a switch point as every call through it (`kova_sim_desc_get`).
static int64_t kova_stream_read(void *world, void *stop, int32_t fd, bool regular, uint8_t *items, size_t count, const char *at) {
    if (world == NULL) return kova_real_file_read(stop, fd, regular, items, count, at);
    struct kova_world *w = kova_sim_change(world, at);
    if (w == NULL) return -KOVA_CANCELLED;
    return kova_sim_desc_get(w, stop, kova_sim_desc(kova_sim_proc_now(w), fd), items, count, at);
}

KOVA_RT int64_t kova_native_os_read(void *world, void *stop, int32_t *file, bool regular, const struct kova_native_mut_bytes *bytes, const char *at) {
    return kova_stream_read(world, stop, *file, regular, bytes->items, bytes->count, at);
}

KOVA_RT int64_t kova_native_os_tty_read(void *world, void *stop, int32_t *file, const struct kova_native_mut_bytes *bytes, const char *at) {
    return kova_stream_read(world, stop, *file, false, bytes->items, bytes->count, at);
}

// Positional I/O never consumes or sets the descriptor's position. Nonempty reads of pipes and
// terminals fail, without waiting for bytes.
KOVA_RT uint8_t kova_native_os_read_exact_at(void *world, void *stop, int32_t fd, uint64_t offset, const struct kova_native_mut_bytes *bytes, const char *at) {
    uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    if (count == 0) return 0;
    if (offset > INT64_MAX) return 4;
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_read_exact_at(w, kova_sim_desc(kova_sim_proc_now(w), fd), offset, items, count);
    }
    return kova_real_read_exact_at(stop, fd, offset, items, count, at);
}

KOVA_RT uint8_t kova_native_os_write_at_ref(void *world, void *stop, int32_t *file, uint64_t offset, const struct kova_native_bytes *bytes, const char *at) {
    const int32_t fd = *file;
    const uint8_t *const items = bytes->items;
    const size_t count = bytes->count;
    if (count == 0) return 0;
    if (offset > INT64_MAX || count > INT64_MAX - offset) return KOVA_NO_SPACE;
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_write_at(w, kova_sim_desc(kova_sim_proc_now(w), fd), offset, items, count);
    }
    return kova_real_write_at(stop, fd, offset, items, count);
}

KOVA_RT uint8_t kova_os_set_size(void *world, void *stop, int32_t *file, uint64_t size, const char *at) {
    const int32_t fd = *file;
    if (size > INT64_MAX) return KOVA_NO_SPACE;
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        const int stopped = kova_stop_reason(stop);
        if (stopped != 0) return (uint8_t)stopped;
        return kova_sim_set_size(w, kova_sim_desc(kova_sim_proc_now(w), fd), size);
    }
    return kova_real_set_size(stop, fd, size);
}

KOVA_RT uint8_t kova_os_file_stat(void *world, void *stop, int32_t fd, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) {
    if (world == NULL) return kova_real_file_stat(fd, kind, size, mode, seconds, nanos);
    struct kova_world *w = kova_sim_here(world, at);
    const int stopped = kova_stop_reason(stop);
    if (stopped != 0) return (uint8_t)stopped;
    kova_sim_file_stat(w, kova_sim_desc(kova_sim_proc_now(w), fd), kind, size, mode, seconds, nanos);
    return 0;
}

// `os::sim_set_stdin(world, bytes)`: the world's standard input holds `bytes`, borrowed, in
// place of what it held unread.
KOVA_RT void kova_core_sim_set_stdin(void *world, const struct kova_native_bytes *bytes, const char *at) {
    struct kova_world *w = kova_sim_here(world, at);
    w->in.f_count = 0;
    w->in_pos = 0;
    kova_put(&w->in, bytes->items, bytes->count);
}

// `os::is_tty(world, fd)`: whether the file descriptor is a terminal, `isatty`'s answer on
// the real OS, for `NULL`, false for one that is closed; in a simulated world, whether the
// process's file refers to its terminal (`testing::set_terminal`), a switch point as every
// call through it.
KOVA_RT bool kova_os_is_tty(void *world, int32_t fd, const char *at) {
    if (world != NULL) {
        struct kova_world *w = kova_sim_here(world, at);
        return kova_sim_is_terminal(w, kova_sim_desc(kova_sim_proc_now(w), fd));
    }
    return kova_real_is_tty(fd);
}

KOVA_RT uint8_t kova_os_file_map(void *world, void *stop, int32_t fd, struct kova_file_mapping *out, const char *at) {
    if (world == NULL) return kova_real_file_map(stop, fd, out);
    struct kova_world *w = kova_sim_here(world, at);
    const int stopped = kova_stop_reason(stop);
    if (stopped) return (uint8_t)stopped;
    struct kova_sim_node *node = kova_sim_fd_node(w, kova_sim_desc(kova_sim_proc_now(w), fd));
    if (!node) return 4;
    struct kova_sim_file *sim = &node->file;
    // As on the real OS, room for the end of the last page, the largest any system has.
    if (sim->size > (uint64_t)PTRDIFF_MAX - 65535) return KOVA_READ_TOO_LARGE;
    const size_t size = (size_t)sim->size;
    uint8_t *data = size ? malloc(size) : NULL;
    if (size && !data) return 4;
    if (!sim->mapping_refs) {
        sim->mapping_refs = malloc(sizeof(size_t));
        if (!sim->mapping_refs) {
            free(data);
            return 4;
        }
        *sim->mapping_refs = 1;
    }
    __atomic_fetch_add(sim->mapping_refs, 1, __ATOMIC_RELAXED);
    kova_sim_file_get(sim, 0, data, size);
    *out = (struct kova_file_mapping){{data, size}, sim->mapping_refs};
    return 0;
}

KOVA_RT void kova_os_mapped_bytes(struct kova_native_bytes *out, const struct kova_file_mapping *m, const char *at) {
    (void)at;
    *out = m->bytes;
}

KOVA_RT void kova_os_file_unmap(struct kova_file_mapping *m, const char *at) {
    (void)at;
    if (m->sim_refs) {
        free((void *)m->bytes.items);
        kova_sim_mapping_drop(m->sim_refs);
    } else if (m->bytes.count) {
        kova_real_file_unmap(&m->bytes);
    }
}
