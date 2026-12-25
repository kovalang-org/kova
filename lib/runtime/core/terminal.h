// `std::tty` operations: the bodies of `std::os`'s `tty_*`. The controlling terminal, on the real OS; a
// simulated world's, under `testing::set_terminal`, is `sim_process.h`'s, with no modes but a count of
// `tty::Raw`.

// What a system answers for its real terminal (`os/sys.h`, "Subjects an OS may lack"): 0, or the failure,
// or the reason `stop` stopped with. No terminal: 5, no such file, from the open, and 4,
// another failure, from the others, which may be asked of a standard stream.
//
// The controlling terminal, open, into `*out`; 5 where the program has none.
KOVA_SYS uint8_t kova_real_tty_open(int32_t *out, const char *at);
KOVA_SYS uint8_t kova_real_tty_size(int32_t fd, uint16_t *columns, uint16_t *rows);
// The next line typed, without its end, into `*line`, echoed unless `secret`: 200 at the end, 201 for one
// longer than `longest`.
KOVA_SYS uint8_t kova_real_tty_read_line(const struct kova_stop *stop, int32_t fd, bool secret, size_t longest, kova_string *line, const char *at);
// Raw, as `os::tty_raw` says, until `kova_real_tty_put_back` of what it gives: a copy of `fd`, and a record of the system's own.
KOVA_SYS uint8_t kova_real_tty_raw(int32_t fd, int32_t *copy, void **mode, const char *at);
KOVA_SYS void kova_real_tty_put_back(int32_t fd, void *mode);
KOVA_SYS void kova_real_tty_close(int32_t fd);

// `os::tty_open(world, mut fd)`.
KOVA_RT uint8_t kova_os_tty_open(void *world, int32_t *out, const char *at) {
    if (world != NULL) return kova_sim_tty_open(kova_sim_here(world, at), out, at);
    return kova_real_tty_open(out, at);
}

// `os::tty_size(world, fd, mut columns, mut rows)`.
KOVA_RT uint8_t kova_os_tty_size(void *world, int32_t fd, uint16_t *columns, uint16_t *rows, const char *at) {
    if (world != NULL) {
        struct kova_world *sw = kova_sim_here(world, at);
        if (!kova_sim_is_terminal(sw, kova_sim_desc(kova_sim_proc_now(sw), fd))) return 4;
        *columns = sw->columns;
        *rows = sw->rows;
        return 0;
    }
    return kova_real_tty_size(fd, columns, rows);
}

// `os::tty_read_line(world, stop, fd, secret, longest, mut line)`: 200 at the end, 201 for a
// line too long.
KOVA_RT uint8_t kova_os_tty_read_line(void *world, void *stop, int32_t *file, bool secret, size_t longest, kova_string *line, const char *at) {
    if (world != NULL) return kova_sim_tty_line(kova_sim_here(world, at), stop, secret, longest, line, at);
    return kova_real_tty_read_line(stop, *file, secret, longest, line, at);
}

// `os::tty_raw(world, fd, mut copy, mut mode)`: raw as `cfmakeraw` makes it, every key read
// as it is pressed, none echoed or sent as a signal, and the output's `\n` left as it is.
KOVA_RT uint8_t kova_os_tty_raw(void *world, int32_t *file, int32_t *copy, void **mode, const char *at) {
    if (world != NULL) {
        // Raw until the copy is closed: what is typed is read as it is, not echoed.
        struct kova_world *sw = kova_sim_here(world, at);
        const int32_t d = kova_sim_desc(kova_sim_proc_now(sw), *file);
        if (!kova_sim_is_terminal(sw, d)) return 4;
        sw->raw++;
        *copy = (int32_t)(3 + kova_sim_open_new(sw, KOVA_SIM_TERMINAL, 0, false, kova_clone_string(KOVA_STRING("/dev/tty", 8), at), at));
        *mode = NULL;
        return 0;
    }
    return kova_real_tty_raw(*file, copy, mode, at);
}

// `os::tty_put_back(world, fd, mode)`.
KOVA_RT void kova_os_tty_put_back(void *world, int32_t fd, void *mode, const char *at) {
    if (world != NULL) {
        struct kova_world *sw = kova_sim_here(world, at);
        sw->raw--;
        kova_os_close(world, fd, at);
        return;
    }
    kova_real_tty_put_back(fd, mode);
}

// `os::tty_close(world, fd)`: a standard stream stays open.
KOVA_RT void kova_os_tty_close(void *world, int32_t fd, const char *at) {
    if (world != NULL) kova_os_close(world, fd, at);
    else if (fd >= 3) kova_real_tty_close(fd);
}
