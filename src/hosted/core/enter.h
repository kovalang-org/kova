// What the loaded runtime gives, and the program or test entered through it.
#include <stdlib.h>
#include <string.h>

bool kovac_hosted_cpu(uint64_t address) {
    return ((bool (KOVA_ABI *)(void))(uintptr_t)address)();
}

void kovac_hosted_register_table(uint64_t handle, uint64_t at, uint64_t size) {
    void (KOVA_ABI *reg)(const unsigned char *, size_t) = (void (KOVA_ABI *)(const unsigned char *, size_t))kovac_hosted_find(handle, "kova_pc_register");
    if (reg != NULL && size != 0) reg((const unsigned char *)(uintptr_t)at, size);
}

// What entering the image calls in the runtime (`kovac_hosted_child`).
static struct {
    void (KOVA_ABI *start)(void);
    void (KOVA_ABI *start_hash)(void);
    const char **note;
    bool *testing;
    bool (KOVA_ABI *heap_end)(void);
    int (KOVA_ABI *status)(void);
    void (KOVA_ABI *start_test_hash)(uint64_t);
    void *(KOVA_ABI *world)(uint64_t, const char *);
    void (KOVA_ABI *drop)(void *, const char *);
} kovac_hosted_rt;

int32_t kovac_hosted_heap_check(uint64_t handle) {
    bool (KOVA_ABI *start)(void) = (bool (KOVA_ABI *)(void))kovac_hosted_find(handle, "kova_heap_check_start");
    bool (KOVA_ABI *end)(void) = (bool (KOVA_ABI *)(void))kovac_hosted_find(handle, "kova_heap_check_end");
    if (start == NULL || end == NULL) return 1;
    if (!start()) return 2;
    kovac_hosted_rt.heap_end = end;
    return 0;
}

bool kovac_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool need_simulated) {
    kovac_hosted_rt.start = (void (KOVA_ABI *)(void))kovac_hosted_find(handle, "kova_start");
    if (kovac_hosted_rt.start == NULL) return false;
    kovac_hosted_rt.start_hash = NULL;
    if (hashes) {
        kovac_hosted_rt.start_hash = (void (KOVA_ABI *)(void))kovac_hosted_find(handle, "kova_start_hash");
        if (kovac_hosted_rt.start_hash == NULL) return false;
    }
    kovac_hosted_rt.note = (const char **)kovac_hosted_find(handle, "kova_panic_path");
    kovac_hosted_rt.testing = (bool *)kovac_hosted_find(handle, "kova_testing");
    if (kovac_hosted_rt.note == NULL || kovac_hosted_rt.testing == NULL) return false;
    if (kind == 0) return true;
    // A test hashes with its own seed, never the system's.
    kovac_hosted_rt.start_hash = NULL;
    kovac_hosted_rt.start_test_hash = NULL;
    if (hashes) {
        kovac_hosted_rt.start_test_hash = (void (KOVA_ABI *)(uint64_t))kovac_hosted_find(handle, "kova_start_test_hash");
        if (kovac_hosted_rt.start_test_hash == NULL) return false;
    }
    kovac_hosted_rt.status = (int (KOVA_ABI *)(void))kovac_hosted_find(handle, "kova_native_test_status");
    if (kovac_hosted_rt.status == NULL) return false;
    if (need_simulated) {
        kovac_hosted_rt.world = (void *(KOVA_ABI *)(uint64_t, const char *))kovac_hosted_find(handle, "kova_native_test_world");
        kovac_hosted_rt.drop = (void (KOVA_ABI *)(void *, const char *))kovac_hosted_find(handle, "kova_os_sim_drop");
        if (kovac_hosted_rt.world == NULL || kovac_hosted_rt.drop == NULL) return false;
    }
    return true;
}

static void kovac_hosted_begin(bool testing, const char *note) {
    *kovac_hosted_rt.testing = testing;
    *kovac_hosted_rt.note = note;
    kovac_hosted_rt.start();
    if (kovac_hosted_rt.start_hash != NULL) kovac_hosted_rt.start_hash();
}

// The ABI of `kova_string` (`runtime/core/core.h`): arguments own none of their bytes.
struct kovac_hosted_arg {
    const uint8_t *ptr;
    size_t len;
    size_t cap;
};

struct kovac_hosted_args {
    const struct kovac_hosted_arg *ptr;
    size_t len;
};

_Noreturn void kovac_hosted_run_program(uint64_t entry, bool returns_status, const uint8_t *bytes, size_t bytes_len,
                                        const uint64_t *lens, size_t count) {
    // The arguments' bytes outlive the caller's lists: `main` may keep them.
    uint8_t *copy = malloc(bytes_len + 1);
    struct kovac_hosted_arg *args = calloc(count + 1, sizeof *args);
    if (copy == NULL || args == NULL) _Exit(125);
    memcpy(copy, bytes, bytes_len);
    size_t at = 0;
    for (size_t i = 0; i < count; i++) {
        args[i].ptr = copy + at;
        args[i].len = (size_t)lens[i];
        at += (size_t)lens[i];
    }
    kovac_hosted_begin(false, NULL);
    int status = 0;
    if (count == 0) {
        if (returns_status) status = ((uint8_t (KOVA_ABI *)(void))(uintptr_t)entry)();
        else ((void (KOVA_ABI *)(void))(uintptr_t)entry)();
    } else {
        const struct kovac_hosted_args all = {args, count};
        if (returns_status) status = ((uint8_t (KOVA_ABI *)(struct kovac_hosted_args))(uintptr_t)entry)(all);
        else ((void (KOVA_ABI *)(struct kovac_hosted_args))(uintptr_t)entry)(all);
    }
    if (kovac_hosted_rt.heap_end != NULL && !kovac_hosted_rt.heap_end()) status = 1;
    exit(status);
}

// The fixture a simulated test takes, by value: its world's two pointer words.
struct kovac_hosted_world {
    void *world;
    void *stop;
};

// A C string of `bytes`, kept until the process ends: a runtime may keep the pointer.
static char *kovac_hosted_string(const uint8_t *bytes, size_t len) {
    char *z = malloc(len + 1);
    if (z == NULL) _Exit(125);
    memcpy(z, bytes, len);
    z[len] = 0;
    return z;
}

// A quiet return is the only result we keep. Give a speculative call less stack
// than a single test, never more: an overflow here gets a second try alone.
bool kovac_hosted_quiet_test(uint64_t entry, uint64_t seed, bool first) {
    volatile uint8_t reserve[4096];
    reserve[seed & 4095] = 0;
    if (first) kovac_hosted_begin(true, NULL);
    if (kovac_hosted_rt.start_test_hash != NULL) kovac_hosted_rt.start_test_hash(seed);
    ((void (KOVA_ABI *)(void))(uintptr_t)entry)();
    return kovac_hosted_rt.status() == 0 && reserve[seed & 4095] == 0;
}

_Noreturn void kovac_hosted_run_test(uint64_t entry, uint64_t seed, bool simulated, bool has_note, const uint8_t *note,
                                     size_t note_len, const uint8_t *testdata, size_t testdata_len) {
    kovac_hosted_begin(true, has_note ? kovac_hosted_string(note, note_len) : NULL);
    if (kovac_hosted_rt.start_test_hash != NULL) kovac_hosted_rt.start_test_hash(seed);
    bool entered = true;
    if (simulated) {
        void *world = kovac_hosted_rt.world(seed, kovac_hosted_string(testdata, testdata_len));
        if (world == NULL) {
            entered = false;
        } else {
            const struct kovac_hosted_world fixture = {world, NULL};
            ((void (KOVA_ABI *)(struct kovac_hosted_world))(uintptr_t)entry)(fixture);
            kovac_hosted_rt.drop(world, "the end of the test");
        }
    } else {
        ((void (KOVA_ABI *)(void))(uintptr_t)entry)();
    }
    const int status = kovac_hosted_rt.status();
    exit(entered ? status : 1);
}
