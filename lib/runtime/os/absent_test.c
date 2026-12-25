// The runtime where the system lacks every subject it may (`os/sys.h`, "Subjects an OS may lack"), built over a
// copy of `prelude.h` whose list names `os/absent/`'s files in place of the system's. Every name answers without
// its subject, a failure or what `os/sys.h` promises and never a success it can't have had, and a simulated world
// still has each. Nor can memory be denied there, so all of it runs on a checking heap that guards no block. It uses
// the C standard's library alone, so any system can run it.
#include "object.c"

#include <stdio.h>

static const char *const here = "the absent suite";
static int checks, failures;

#define CHECK(ok) check((ok), #ok, __LINE__)
static void check(bool ok, const char *what, int line) {
    checks++;
    if (ok) return;
    failures++;
    fprintf(stderr, "absent_test.c:%d: failed: %s\n", line, what);
}

// Arguments as native code gives them, by address.
#define STR(s) (&(const kova_string){(const uint8_t *)(s), sizeof(s) - 1, 0})
#define BYTES(s) (&(const struct kova_native_bytes){(const uint8_t *)(s), sizeof(s) - 1})
#define INTO(buf) (&(const struct kova_native_mut_bytes){(buf), sizeof(buf)})
#define NONE (&(const struct kova_native_strings){NULL, 0})

static bool same(kova_string s, const char *t) {
    return s.len == strlen(t) && memcmp(s.ptr, t, s.len) == 0;
}

// ── The real world, which has nothing ───────────────────────────────────────────────────────
// What a call that fails leaves as it was.
static kova_string kept = KOVA_STRING("kept", 4);
static uint8_t buf[8], kind;
static uint16_t columns, rows;
static uint32_t mode, nanos[3], code;
static uint64_t size, ids[2];
static int64_t seconds[3];
static size_t sent;
static int32_t file = 3;

static void test_no_disk(void) {
    void *walk = NULL;
    bool one = true;
    CHECK(kova_native_os_open(NULL, STR("a"), 0, 0, &kind, here) == -4 && kind == 0);
    CHECK(kova_native_os_open(NULL, STR("a"), 1, 0666, &kind, here) == -4);
    CHECK(kova_native_os_realpath(STR("a"), &kept, here) == 4);
    CHECK(kova_native_os_stat(STR("a"), true, &kind, &size, &mode, &seconds[0], &nanos[0], here) == 4);
    CHECK(kova_native_os_readdir(STR("."), &kept, here) == 4);
    CHECK(kova_native_os_walk_open(NULL, NULL, STR("."), &walk, here) == 4 && walk == NULL);
    CHECK(kova_native_os_mkdir(STR("a"), 0777, here) == 4);
    CHECK(kova_native_os_remove(STR("a"), here) == 4);
    CHECK(kova_native_os_remove_tree(STR("a"), here) == 4);
    CHECK(kova_native_os_rename(STR("a"), STR("b"), here) == 4);
    CHECK(kova_native_os_symlink(STR("a"), STR("b"), here) == 4);
    CHECK(kova_native_os_readlink(STR("a"), &kept, here) == 4);
    CHECK(kova_native_os_same_file(STR("a"), STR("a"), &one, here) == 4 && !one);
    CHECK(kova_native_os_chmod(STR("a"), 0600, here) == 4);
    CHECK(kova_native_os_set_mtime(STR("a"), 0, 0, here) == 4);
    CHECK(kova_os_mkdtemp(&kept, here) == 4);
    CHECK(kova_os_sync(file, here) == 4);
    CHECK(kova_native_os_sync_dir(STR("."), here) == 4);
    int32_t dir = -1;
    CHECK(kova_native_os_draft_open(STR("a"), false, 0666, &dir, &kept, &kept, here) == -4 && dir == -1);
    CHECK(kova_native_os_draft_finish(file, file, STR("a"), false, 0666, &kept, here) == 4);
    kova_native_os_draft_drop(NULL, file, file, STR("a"), here);
    int32_t lock = -1;
    CHECK(kova_native_os_file_lock(NULL, NULL, STR("a"), 0666, &lock, here) == 4 && lock == -1);
    kova_os_file_unlock(NULL, file, here);
    // Under an open directory, in either world.
#ifdef KOVA_SYS_NO_WORLD
    void *worlds[] = {NULL};
#else
    void *worlds[] = {NULL, kova_os_sim_new(1, here)};
#endif
    for (size_t i = 0; i < sizeof worlds / sizeof *worlds; i++) {
        void *in = worlds[i];
        CHECK(kova_native_os_open_entry(in, NULL, -1, STR("a"), 0, here) == -4);
        CHECK(kova_native_os_lock_entry(in, NULL, file, STR("a"), false, true, &lock, here) == 4 && lock == -1);
        CHECK(kova_os_file_snapshot(in, file, &ids[0], &ids[1], &size, &seconds[0], &nanos[0], &seconds[1], &nanos[1], &seconds[2], &nanos[2], here) == 4);
        CHECK(kova_os_file_touch_atime(in, file, here) == 4);
    }
    CHECK(kova_native_os_readdir_entry(file, &kept, here) == 4);
    CHECK(kova_native_os_edit_entry(file, STR("a"), 0, here) == 4);
    CHECK(kova_native_os_link_entry(file, STR("a"), file, STR("b"), here) == 4);
    CHECK(kova_native_os_move_entry(file, STR("a"), file, STR("b"), true, here) == 4);
#ifndef KOVA_SYS_NO_WORLD
    // A test that was given files has them or fails; one given none runs.
    CHECK(kova_testdata_load(worlds[1], "testdata", here) == 4);
    CHECK(kova_testdata_load(worlds[1], NULL, here) == 0 && kova_testdata_load(worlds[1], "", here) == 0);
    kova_os_sim_drop(worlds[1], here);
#endif
}

static void test_no_environment(void) {
    kova_string value;
    CHECK(!kova_native_os_has_env(STR("PATH"), here));
    kova_native_os_env_into(&value, STR("PATH"), here);
    CHECK(value.len == 0);
    kova_drop_string(&value);
    CHECK(kova_os_env_at(NULL, 0, &kept, &kept, here) == 2);
}

static void test_no_streams(void) {
    struct kova_file_mapping map = {0};
    CHECK(kova_native_os_read(NULL, NULL, &file, false, INTO(buf), here) == -4);
    CHECK(kova_native_os_tty_read(NULL, NULL, &file, INTO(buf), here) == -4);
    CHECK(kova_native_os_read_exact_at(NULL, NULL, file, 0, INTO(buf), here) == 4);
    CHECK(kova_native_os_write_at_ref(NULL, NULL, &file, 0, BYTES("a"), here) == 4);
    CHECK(kova_os_set_size(NULL, NULL, &file, 0, here) == 4);
    CHECK(kova_os_file_stat(NULL, NULL, file, &kind, &size, &mode, &seconds[0], &nanos[0], here) == 4);
    CHECK(kova_os_file_map(NULL, NULL, file, &map, here) == 4 && map.bytes.count == 0);
    kova_real_file_unmap(&map.bytes);
    CHECK(kova_os_read_all(NULL, &file, 0, 100, &kept, here) == 4);
    CHECK(kova_native_os_file_write_ref(NULL, &file, BYTES("a"), here) == 4);
    for (int32_t fd = 0; fd < 3; fd++) CHECK(!kova_os_is_tty(NULL, fd, here));
    kova_os_close(NULL, file, here);
}

static void test_no_printing(void) {
    CHECK(kova_os_print_write(NULL, false, (const uint8_t *)"a", 1, here) == 4);
    CHECK(kova_os_print_write(NULL, true, (const uint8_t *)"a", 1, here) == 4);
}

static void test_no_terminal(void) {
    int32_t fd = -1;
    void *before = NULL;
    CHECK(kova_os_tty_open(NULL, &fd, here) == 5 && fd == -1);
    CHECK(kova_os_tty_size(NULL, 0, &columns, &rows, here) == 4);
    CHECK(kova_os_tty_read_line(NULL, NULL, &file, true, 100, &kept, here) == 4);
    CHECK(kova_os_tty_raw(NULL, &file, &fd, &before, here) == 4 && fd == -1);
    CHECK(kova_native_os_tty_write_ref(NULL, file, BYTES("a"), here) == 4);
    kova_os_tty_put_back(NULL, file, before, here);
    kova_os_tty_close(NULL, file, here);
    kova_tty_put_back();
}

static void test_no_network(void) {
    void *made = NULL;
    CHECK(kova_native_os_net_listen(NULL, NULL, STR("127.0.0.1:0"), &made, here) == KOVA_NET_OTHER && made == NULL);
    CHECK(kova_native_os_net_connect(NULL, NULL, STR("127.0.0.1:80"), &made, here) == KOVA_NET_OTHER && made == NULL);
    // One that such a system never makes.
    struct kova_sock *s = kova_sock_new(NULL, -1, false, here);
    void *listener = s;
    CHECK(kova_os_net_accept(NULL, NULL, &listener, &made, here) == KOVA_NET_OTHER && made == NULL);
    CHECK(kova_native_os_net_read(NULL, NULL, s, INTO(buf), here) == -KOVA_NET_OTHER);
    CHECK(kova_native_os_net_write_counted_ref(NULL, NULL, s, BYTES("a"), &sent, here) == KOVA_NET_OTHER && sent == 0);
    CHECK(kova_native_os_net_write_unanswered_ref(NULL, NULL, s, BYTES("a"), &sent, here) == KOVA_NET_OTHER && sent == 0);
    CHECK(kova_os_net_stale(NULL, s, here));
    kova_os_net_watch(NULL, s, NULL, here);
    kova_os_net_unwatch(s, here);
    kova_os_net_drop(s, 0, here);
    free(s);
}

static void test_no_processes(void) {
    uint8_t failure = 0, signal = 0;
    int32_t ends[2] = {-1, -1};
    CHECK(kova_os_process_pid(NULL, here) == 0);
    CHECK(kova_os_process_executable(NULL, &kept, here) == 4);
    CHECK(kova_native_os_process_start_ref(NULL, STR("sh"), NONE, NONE, NONE, false, STR(""), false, 0, -1, BYTES(""), -1, -1, &failure, here) == NULL && failure == 4);
    CHECK(kova_os_process_pipe(NULL, &ends[0], &ends[1], here) == 4 && ends[0] == -1 && ends[1] == -1);
    CHECK(kova_native_os_process_find_ref(NULL, STR("sh"), NONE, NONE, &kept, here) == KOVA_UNKNOWN_PROGRAM);
    // One that such a system never makes.
    void *child = NULL;
    CHECK(kova_os_child_wait(NULL, NULL, &child, &code, &signal, here) == 4);
    CHECK(kova_os_process_output(NULL, NULL, child, &code, &signal, &kept, &kept, here) == 4);
    CHECK(kova_os_child_signal(NULL, child, 15, here) == 4);
    CHECK(kova_os_child_pid(NULL, child, here) == 0);
    kova_os_child_detach(NULL, child, here);
    kova_os_child_drop(NULL, child, here);
}

static void test_no_signals(void) {
    const uint8_t interrupt = kova_os_signal_number(0, here);
    CHECK(interrupt == 2 && kova_os_signal_last(here) >= 31);
    void *stop = kova_os_stop_on(NULL, UINT64_C(1) << (interrupt - 1), here);
    CHECK(!kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    CHECK(kova_signals.first == NULL);
}

#ifndef KOVA_SYS_NO_WORLD
// ── A simulated world, which has everything ─────────────────────────────────────────────────
static void test_simulated_files(void *w) {
    kova_string text = {0}, value;
    CHECK(kova_native_os_sim_mkdir(w, STR("d"), 0777, here) == 0);
    const int32_t out = kova_native_os_sim_open(w, STR("d/a"), 1, 0666, here);
    CHECK(out >= 3 && kova_os_sim_write(w, out, (const uint8_t *)"hello", 5, here) == 0);
    kova_os_close(w, out, here);
    CHECK(kova_native_os_sim_stat(w, STR("d/a"), true, &kind, &size, &mode, &seconds[0], &nanos[0], here) == 0 && kind == 1 && size == 5);
    int32_t in = kova_native_os_sim_open(w, STR("d/a"), 0, 0, here);
    CHECK(kova_native_os_read(w, NULL, &in, true, INTO(buf), here) == 5 && memcmp(buf, "hello", 5) == 0);
    kova_os_close(w, in, here);
    int32_t lock = -1;
    CHECK(kova_native_os_file_lock(w, NULL, STR("d/lock"), 0666, &lock, here) == 0);
    kova_os_file_unlock(w, lock, here);
    void *walk = NULL;
    size_t depth = 0, count = 0;
    CHECK(kova_native_os_walk_open(w, NULL, STR("d"), &walk, here) == 0);
    while (walk != NULL && kova_os_walk_next(&walk, w, NULL, &text, &kind, &depth, here) == 0) count += walk != NULL;
    CHECK(count == 2);
    kova_native_os_sim_set_env(w, STR("NAME"), STR("value"), here);
    kova_native_os_sim_env_into(&value, w, STR("NAME"), here);
    CHECK(same(value, "value"));
    kova_drop_string(&value);
    kova_drop_string(&text);
}

static void test_simulated_terminal(void *w) {
    int32_t fd = -1;
    kova_string line = {0};
    CHECK(kova_os_tty_open(w, &fd, here) == 5);
    kova_os_sim_set_terminal(w, 80, 24, here);
    kova_core_sim_set_stdin(w, BYTES("typed\n"), here);
    CHECK(kova_os_tty_open(w, &fd, here) == 0);
    CHECK(kova_os_tty_size(w, fd, &columns, &rows, here) == 0 && columns == 80 && rows == 24);
    CHECK(kova_os_tty_read_line(w, NULL, &fd, false, 100, &line, here) == 0 && same(line, "typed"));
    kova_os_tty_close(w, fd, here);
    kova_drop_string(&line);
}

static void test_simulated_network(void *w) {
    void *listener = NULL, *client = NULL, *server = NULL;
    CHECK(kova_native_os_net_listen(w, NULL, STR("127.0.0.1:80"), &listener, here) == 0);
    CHECK(kova_native_os_net_connect(w, NULL, STR("127.0.0.1:80"), &client, here) == 0);
    CHECK(kova_os_net_accept(w, NULL, &listener, &server, here) == 0);
    CHECK(kova_native_os_net_write_ref(w, NULL, client, BYTES("ping"), here) == 0);
    CHECK(kova_native_os_net_read(w, NULL, server, INTO(buf), here) == 4 && memcmp(buf, "ping", 4) == 0);
    void *const socks[] = {client, server};
    for (int i = 0; i < 4; i++) kova_os_net_drop(socks[i / 2], (uint8_t)(i % 2), here);
    kova_os_net_drop(listener, 0, here);
}

static KOVA_ABI uint8_t program(struct SimProgram *cell, const struct kova_sim_child_io *io, uint8_t *proc) {
    (void)cell;
    kova_string arg = {0};
    CHECK(kova_os_sim_process_arg(proc, 1, &arg, here));
    CHECK(kova_os_sim_write(io->root.world, 1, arg.ptr, arg.len, here) == 0);
    kova_drop_string(&arg);
    return 3;
}

static void test_simulated_processes(void *w) {
    uint8_t failure = 0, signal = 1;
    kova_string out = {0}, err = {0};
    CHECK(kova_native_os_sim_set_program(w, STR("/bin/echo"), kova_alloc(1, here), program, here) == 0);
    const struct kova_native_strings args = {STR("said"), 1};
    void *child = kova_native_os_process_start_ref(w, STR("/bin/echo"), &args, NONE, NONE, false, STR(""), false, 0, -1, BYTES(""), -3, -3, &failure, here);
    CHECK(child != NULL && failure == 0);
    if (child == NULL) return;
    CHECK(kova_os_process_output(w, NULL, child, &code, &signal, &out, &err, here) == 0);
    CHECK(code == 3 && signal == 0 && same(out, "said") && err.len == 0);
    kova_os_child_drop(w, child, here);
    kova_drop_string(&out);
    kova_drop_string(&err);
}

static void test_simulated_signals(void *w) {
    const uint8_t interrupt = kova_os_signal_number(0, here), change = kova_os_signal_number(13, here);
    void *stop = kova_os_stop_on(w, UINT64_C(1) << (interrupt - 1), here);
    CHECK(kova_os_sim_signal(w, interrupt, here) && kova_os_stop_requested(stop, here));
    kova_os_stop_drop(stop, here);
    CHECK(kova_os_sim_signal(w, change, here) && !kova_os_sim_signal(w, interrupt, here));
}
#endif

// ── The checking heap, where memory can't be denied ─────────────────────────────────────────
static bool filled(const uint8_t *p, uint8_t byte, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (p[i] != byte) return false;
    return true;
}

static void test_heap(void) {
    static const size_t sizes[] = {1, 24, 4096, KOVA_HEAP_LARGE, (size_t)1 << 20, KOVA_HEAP_HELD_BYTES + 1};
    for (size_t alignment = 16; alignment <= 65536; alignment *= 2)
        for (size_t i = 0; i < sizeof sizes / sizeof *sizes; i++) {
            const size_t n = sizes[i];
            uint8_t *p = kova_resize_aligned(NULL, n, 1, here, alignment);
            CHECK(((uintptr_t)p & (alignment - 1)) == 0);
            memset(p, 5, n);
            uint8_t *q = kova_resize_aligned(p, n + 1, 1, here, alignment);
            CHECK(((uintptr_t)q & (alignment - 1)) == 0 && filled(q, 5, n));
            // The old one is held, poisoned, unless it is larger than all that may be.
            if (n < KOVA_HEAP_HELD_BYTES / 2) CHECK(q != p && filled(p, KOVA_HEAP_POISON, n));
            free(q);
        }
    CHECK(kova_heap_guards == NULL && kova_heap_held_guarded == 0);
}

int main(int argc, char **argv) {
    (void)argc, (void)argv;
    CHECK(kova_heap_check_start());
    kova_start();
    // Over a system that has them, the calls below would change its files.
    CHECK(kova_os_cwd(&kept, here) == 4);
    if (failures != 0) return 1;
    test_no_disk();
    test_no_environment();
    test_no_streams();
    test_no_printing();
    test_no_terminal();
    test_no_network();
    test_no_processes();
    test_no_signals();
    CHECK(same(kept, "kept") && columns == 0 && rows == 0 && size == 0 && code == 0);
#ifndef KOVA_SYS_NO_WORLD
    void *w = kova_os_sim_new(7, here);
    test_simulated_files(w);
    test_simulated_terminal(w);
    test_simulated_network(w);
    test_simulated_processes(w);
    test_simulated_signals(w);
    kova_os_sim_drop(w, here);
#endif
    test_heap();
    kova_drop_string(&kept);
    CHECK(kova_heap_check_end());
    // The report of a write to a freed block, which nothing stopped, isn't this suite's to print.
    uint8_t *freed = kova_resize_aligned(NULL, 100, 1, here, 64);
    free(freed);
    CHECK(kova_heap_held_count > 0 && !kova_heap_written(freed, 100));
    freed[99] = 1;
    CHECK(kova_heap_written(freed, 100));
    if (failures != 0) {
        fprintf(stderr, "absent conformance: %d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("absent conformance: %d checks passed\n", checks);
    return 0;
}
