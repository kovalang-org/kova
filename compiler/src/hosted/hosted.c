// The hosted helper's system calls and its calls into what it loaded (`hosted.h`). Only
// GNU/Linux loads images in memory here; elsewhere each call refuses.
#define _GNU_SOURCE
#include "hosted.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef __linux__
#include <dlfcn.h>
#include <link.h>
#include <sys/mman.h>
#endif

extern char **environ;

bool kova_hosted_supported(void) {
#ifdef __linux__
    return true;
#else
    return false;
#endif
}

bool kova_hosted_no_alt_stack(void) {
    stack_t none;
    memset(&none, 0, sizeof none);
    none.ss_flags = SS_DISABLE;
#ifdef __APPLE__
    // Darwin checks the size even when disabling the stack.
    none.ss_size = 32768;
#endif
    return sigaltstack(&none, NULL) == 0;
}

uint64_t kova_hosted_page_size(void) {
    return (uint64_t)sysconf(_SC_PAGESIZE);
}

#ifdef __linux__

uint64_t kova_hosted_map(uint64_t size, uint64_t alignment, int32_t *err) {
    const uint64_t page = kova_hosted_page_size();
    // Include zero fill and alignment slack, not just the bytes sent over exec.
    const uint64_t slack = alignment - page;
    if (size > UINT64_MAX - slack || size + slack > (uint64_t)1 << 30) {
        *err = 1;
        return 0;
    }
    const size_t length = (size_t)(size + slack);
    uint8_t *bytes = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (bytes == MAP_FAILED) {
        *err = errno == ENOMEM ? 2 : 1;
        return 0;
    }
    const uintptr_t skip = (0 - (uintptr_t)bytes) & (alignment - 1);
    if (skip != 0) munmap(bytes, skip);
    if (skip + size < length) munmap(bytes + skip + size, length - skip - size);
    return (uint64_t)(uintptr_t)(bytes + skip);
}

void kova_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len) {
    memcpy((void *)(uintptr_t)at, bytes, bytes_len);
}

bool kova_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                         uint64_t constants_size) {
    uint8_t *start = (uint8_t *)(uintptr_t)base;
#if defined(__aarch64__)
    // Code written as data reaches the instruction stream only after a flush on arm64.
    if (code_size != 0) __builtin___clear_cache((char *)start + code_offset, (char *)start + code_offset + code_size);
#endif
    if (code_size != 0 && mprotect(start + code_offset, code_size, PROT_READ | PROT_EXEC) != 0) return false;
    if (constants_size != 0 && mprotect(start + constants_offset, constants_size, PROT_READ) != 0) return false;
    return true;
}

void kova_hosted_unmap(uint64_t base, uint64_t size) {
    munmap((void *)(uintptr_t)base, size);
}

size_t kova_hosted_exe(uint8_t *out, size_t out_len) {
    const ssize_t n = readlink("/proc/self/exe", (char *)out, out_len);
    if (n < 0) return 0;
    return (size_t)n;
}

uint64_t kova_hosted_open(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return 0;
    void *handle = dlopen(z, RTLD_NOW);
    free(z);
    return (uint64_t)(uintptr_t)handle;
}

uint64_t kova_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len) {
    char *z = strndup((const char *)name, name_len);
    if (z == NULL) return 0;
    void *at = dlsym((void *)(uintptr_t)handle, z);
    free(z);
    return (uint64_t)(uintptr_t)at;
}

// The executable segments (start, size) of the objects imports bound to: all of an object's or
// none.
static uint64_t kova_hosted_code[32][2];
static size_t kova_hosted_code_len;

// Makes room for an object's `count` executable segments; false when they never fit.
static bool kova_hosted_room(size_t count) {
    if (count > 32) return false;
    if (32 - kova_hosted_code_len < count) kova_hosted_code_len = 0;
    return true;
}

struct kova_hosted_search {
    uint64_t address;
};

// The loader's list of objects gives each one's segments, so nothing searches a symbol table,
// as `dladdr` does for the nearest symbol. 1 once an object holds the address.
static int kova_hosted_each(struct dl_phdr_info *info, size_t size, void *data) {
    (void)size;
    const uint64_t address = ((struct kova_hosted_search *)data)->address;
    size_t count = 0;
    bool holds = false;
    for (size_t i = 0; i < info->dlpi_phnum; i++) {
        const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
        if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X)) continue;
        count++;
        holds = holds || address - (info->dlpi_addr + ph->p_vaddr) < ph->p_memsz;
    }
    if (!holds) return 0;
    if (kova_hosted_room(count)) {
        for (size_t i = 0; i < info->dlpi_phnum; i++) {
            const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
            if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X)) continue;
            kova_hosted_code[kova_hosted_code_len][0] = info->dlpi_addr + ph->p_vaddr;
            kova_hosted_code[kova_hosted_code_len][1] = ph->p_memsz;
            kova_hosted_code_len++;
        }
    }
    return 1;
}

bool kova_hosted_in_code(uint64_t address) {
    for (size_t i = 0; i < kova_hosted_code_len; i++)
        if (address - kova_hosted_code[i][0] < kova_hosted_code[i][1]) return true;
    struct kova_hosted_search search = {address};
    return dl_iterate_phdr(kova_hosted_each, &search) != 0;
}

void kova_hosted_register_table(uint64_t handle, uint64_t at, uint64_t size) {
    void (*reg)(const unsigned char *, size_t) = (void (*)(const unsigned char *, size_t))dlsym((void *)(uintptr_t)handle, "kova_pc_register");
    if (reg != NULL && size != 0) reg((const unsigned char *)(uintptr_t)at, size);
}

// What entering the image calls in the runtime (`kova_hosted_child`).
static struct {
    void (*start)(void);
    void (*start_hash)(void);
    const char **note;
    bool *testing;
    bool (*heap_end)(void);
    int (*status)(void);
    void (*start_test_hash)(uint64_t);
    void *(*world)(uint64_t, const char *);
    void (*drop)(void *, const char *);
} kova_hosted_rt;

int32_t kova_hosted_heap_check(uint64_t handle) {
    void *h = (void *)(uintptr_t)handle;
    bool (*start)(void) = (bool (*)(void))dlsym(h, "kova_heap_check_start");
    bool (*end)(void) = (bool (*)(void))dlsym(h, "kova_heap_check_end");
    if (start == NULL || end == NULL) return 1;
    if (!start()) return 2;
    kova_hosted_rt.heap_end = end;
    return 0;
}

bool kova_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool simulated) {
    void *h = (void *)(uintptr_t)handle;
    kova_hosted_rt.start = (void (*)(void))dlsym(h, "kova_start");
    if (kova_hosted_rt.start == NULL) return false;
    kova_hosted_rt.start_hash = NULL;
    if (hashes) {
        kova_hosted_rt.start_hash = (void (*)(void))dlsym(h, "kova_start_hash");
        if (kova_hosted_rt.start_hash == NULL) return false;
    }
    kova_hosted_rt.note = (const char **)dlsym(h, "kova_panic_path");
    kova_hosted_rt.testing = (bool *)dlsym(h, "kova_testing");
    if (kova_hosted_rt.note == NULL || kova_hosted_rt.testing == NULL) return false;
    if (kind == 0) return true;
    // A test hashes with its own seed, never the system's.
    kova_hosted_rt.start_hash = NULL;
    kova_hosted_rt.start_test_hash = NULL;
    if (hashes) {
        kova_hosted_rt.start_test_hash = (void (*)(uint64_t))dlsym(h, "kova_start_test_hash");
        if (kova_hosted_rt.start_test_hash == NULL) return false;
    }
    kova_hosted_rt.status = (int (*)(void))dlsym(h, "kova_native_test_status");
    if (kova_hosted_rt.status == NULL) return false;
    if (simulated) {
        kova_hosted_rt.world = (void *(*)(uint64_t, const char *))dlsym(h, "kova_native_test_world");
        kova_hosted_rt.drop = (void (*)(void *, const char *))dlsym(h, "kova_os_sim_drop");
        if (kova_hosted_rt.world == NULL || kova_hosted_rt.drop == NULL) return false;
    }
    return true;
}

static void kova_hosted_begin(bool testing, const char *note) {
    *kova_hosted_rt.testing = testing;
    *kova_hosted_rt.note = note;
    kova_hosted_rt.start();
    if (kova_hosted_rt.start_hash != NULL) kova_hosted_rt.start_hash();
}

// The ABI of `kova_string` (`runtime/core/core.h`): arguments own none of their bytes.
struct kova_hosted_arg {
    const uint8_t *ptr;
    size_t len;
    size_t cap;
};

struct kova_hosted_args {
    const struct kova_hosted_arg *ptr;
    size_t len;
};

_Noreturn void kova_hosted_run_program(uint64_t entry, bool returns_status, const uint8_t *bytes, size_t bytes_len,
                                       const uint64_t *lens, size_t count) {
    // The arguments' bytes outlive the caller's lists: `main` may keep them.
    uint8_t *copy = malloc(bytes_len + 1);
    struct kova_hosted_arg *args = calloc(count + 1, sizeof *args);
    if (copy == NULL || args == NULL) _exit(125);
    memcpy(copy, bytes, bytes_len);
    size_t at = 0;
    for (size_t i = 0; i < count; i++) {
        args[i].ptr = copy + at;
        args[i].len = (size_t)lens[i];
        at += (size_t)lens[i];
    }
    kova_hosted_begin(false, NULL);
    int status = 0;
    if (count == 0) {
        if (returns_status) status = ((uint8_t (*)(void))(uintptr_t)entry)();
        else ((void (*)(void))(uintptr_t)entry)();
    } else {
        const struct kova_hosted_args all = {args, count};
        if (returns_status) status = ((uint8_t (*)(struct kova_hosted_args))(uintptr_t)entry)(all);
        else ((void (*)(struct kova_hosted_args))(uintptr_t)entry)(all);
    }
    if (kova_hosted_rt.heap_end != NULL && !kova_hosted_rt.heap_end()) status = 1;
    exit(status);
}

// The fixture a simulated test takes, by value: its world's two pointer words.
struct kova_hosted_world {
    void *world;
    void *stop;
};

// A C string of `bytes`, kept until the process ends: a runtime may keep the pointer.
static char *kova_hosted_string(const uint8_t *bytes, size_t len) {
    char *z = malloc(len + 1);
    if (z == NULL) _exit(125);
    memcpy(z, bytes, len);
    z[len] = 0;
    return z;
}

_Noreturn void kova_hosted_run_test(uint64_t entry, uint64_t seed, bool has_note, const uint8_t *note,
                                    size_t note_len, const uint8_t *testdata, size_t testdata_len) {
    kova_hosted_begin(true, has_note ? kova_hosted_string(note, note_len) : NULL);
    if (kova_hosted_rt.start_test_hash != NULL) kova_hosted_rt.start_test_hash(seed);
    bool entered = true;
    if (kova_hosted_rt.world != NULL) {
        void *world = kova_hosted_rt.world(seed, kova_hosted_string(testdata, testdata_len));
        if (world == NULL) {
            entered = false;
        } else {
            const struct kova_hosted_world fixture = {world, NULL};
            ((void (*)(struct kova_hosted_world))(uintptr_t)entry)(fixture);
            kova_hosted_rt.drop(world, "the end of the test");
        }
    } else {
        ((void (*)(void))(uintptr_t)entry)();
    }
    const int status = kova_hosted_rt.status();
    exit(entered ? status : 1);
}

#else

uint64_t kova_hosted_map(uint64_t size, uint64_t alignment, int32_t *err) {
    (void)size;
    (void)alignment;
    *err = 1;
    return 0;
}

void kova_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len) {
    (void)at;
    (void)bytes;
    (void)bytes_len;
}

bool kova_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                         uint64_t constants_size) {
    (void)base;
    (void)code_offset;
    (void)code_size;
    (void)constants_offset;
    (void)constants_size;
    return false;
}

void kova_hosted_unmap(uint64_t base, uint64_t size) {
    (void)base;
    (void)size;
}

size_t kova_hosted_exe(uint8_t *out, size_t out_len) {
    (void)out;
    (void)out_len;
    return 0;
}

uint64_t kova_hosted_open(const uint8_t *path, size_t path_len) {
    (void)path;
    (void)path_len;
    return 0;
}

uint64_t kova_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len) {
    (void)handle;
    (void)name;
    (void)name_len;
    return 0;
}

bool kova_hosted_in_code(uint64_t address) {
    (void)address;
    return false;
}

void kova_hosted_register_table(uint64_t handle, uint64_t at, uint64_t size) {
    (void)handle;
    (void)at;
    (void)size;
}

int32_t kova_hosted_heap_check(uint64_t handle) {
    (void)handle;
    return 1;
}

bool kova_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool simulated) {
    (void)handle;
    (void)kind;
    (void)hashes;
    (void)simulated;
    return false;
}

_Noreturn void kova_hosted_run_program(uint64_t entry, bool returns_status, const uint8_t *bytes, size_t bytes_len,
                                       const uint64_t *lens, size_t count) {
    (void)entry;
    (void)returns_status;
    (void)bytes;
    (void)bytes_len;
    (void)lens;
    (void)count;
    _exit(125);
}

_Noreturn void kova_hosted_run_test(uint64_t entry, uint64_t seed, bool has_note, const uint8_t *note,
                                    size_t note_len, const uint8_t *testdata, size_t testdata_len) {
    (void)entry;
    (void)seed;
    (void)has_note;
    (void)note;
    (void)note_len;
    (void)testdata;
    (void)testdata_len;
    _exit(125);
}

#endif

int32_t kova_hosted_chdir(const uint8_t *path, size_t path_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return ENOMEM;
    const int failed = chdir(z);
    const int err = errno;
    free(z);
    return failed == 0 ? 0 : err;
}

int32_t kova_hosted_write_file(const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len) {
    char *z = strndup((const char *)path, path_len);
    if (z == NULL) return ENOMEM;
    const int fd = open(z, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    const int open_err = errno;
    free(z);
    if (fd < 0) return open_err;
    size_t done = 0;
    while (done < data_len) {
        const ssize_t n = write(fd, data + done, data_len - done);
        if (n < 0) {
            if (errno == EINTR) continue;
            const int err = errno;
            close(fd);
            return err;
        }
        done += (size_t)n;
    }
    return close(fd) == 0 ? 0 : errno;
}

void kova_hosted_drop_environ(const uint8_t *drop, size_t count) {
    size_t kept = 0, i = 0;
    for (; environ[i] != NULL; i++) {
        if (i < count && drop[i] != 0) continue;
        environ[kept++] = environ[i];
    }
    environ[kept] = NULL;
}
