// The hosted helper's system calls and its calls into what it loaded (`hosted.h`).
#define _GNU_SOURCE
#include "hosted.h"
#include "../host/host.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <dlfcn.h>
#include <sys/mman.h>
#include <sys/socket.h>
#ifdef __linux__
#include <link.h>
#else
#include <libkern/OSCacheControl.h>
#include <libproc.h>
#include <mach-o/loader.h>
#include <pthread.h>
#endif

extern char **environ;

bool kova_hosted_no_alt_stack(void) {
    stack_t none;
    memset(&none, 0, sizeof none);
    none.ss_flags = SS_DISABLE;
#ifdef __APPLE__
    // Darwin checks the size even when disabling the stack.
    none.ss_size = 32768;
    // The helper is dispatched from `main` there, so the compiler's runtime started first. A
    // fault the loaded runtime passes on ends the process, as in a written program.
    signal(SIGSEGV, SIG_DFL);
    signal(SIGBUS, SIG_DFL);
#endif
    return sigaltstack(&none, NULL) == 0;
}

uint64_t kova_hosted_page_size(void) {
    return (uint64_t)sysconf(_SC_PAGESIZE);
}

#ifdef __APPLE__
#if defined(__aarch64__)
#include "jit_retry.h"
#endif

static void jit_write_mode(void) {
#if defined(__aarch64__)
    // A signal disposition is process-wide. Only the single-threaded helper startup
    // can borrow it; other callers make the ordinary uncaught switch.
    if (kova_hosted_single_thread() && jit_retry(pthread_jit_write_protect_np, nanosleep)) return;
#endif
    pthread_jit_write_protect_np(0);
}
#endif

uint64_t kova_hosted_map(uint64_t size, uint64_t alignment, uint64_t tail, int32_t *err) {
    const uint64_t page = kova_hosted_page_size();
    // Include zero fill and alignment slack, not just the bytes sent over exec.
    const uint64_t slack = alignment - page;
    if (size > UINT64_MAX - slack || size + slack > (uint64_t)1 << 30) {
        *err = 1;
        return 0;
    }
    const size_t length = (size_t)(size + slack);
    int prot = PROT_READ | PROT_WRITE;
    int flags = MAP_PRIVATE | MAP_ANONYMOUS;
#ifdef __APPLE__
    prot |= PROT_EXEC;
    flags |= MAP_JIT;
#else
    (void)tail;
#endif
    uint8_t *bytes = mmap(NULL, length, prot, flags, -1, 0);
    if (bytes == MAP_FAILED) {
        *err = errno == ENOMEM ? 2 : 1;
        return 0;
    }
    const uintptr_t skip = (0 - (uintptr_t)bytes) & (alignment - 1);
    if (skip != 0) munmap(bytes, skip);
    if (skip + size < length) munmap(bytes + skip + size, length - skip - size);
    bytes += skip;
#ifdef __APPLE__
    // The thread's JIT permission applies only to code. Data must be writable even in
    // execute mode, and constants must be protectable with mprotect.
    if (tail < size && mmap(bytes + tail, size - tail, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == MAP_FAILED) {
        munmap(bytes, size);
        *err = 1;
        return 0;
    }
    jit_write_mode();
#endif
    return (uint64_t)(uintptr_t)bytes;
}

void kova_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len) {
    memcpy((void *)(uintptr_t)at, bytes, bytes_len);
}

bool kova_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                         uint64_t constants_size) {
    uint8_t *start = (uint8_t *)(uintptr_t)base;
#ifdef __APPLE__
    pthread_jit_write_protect_np(1);
    if (code_size != 0) sys_icache_invalidate(start + code_offset, code_size);
#else
#if defined(__aarch64__)
    if (code_size != 0) __builtin___clear_cache((char *)start + code_offset, (char *)start + code_offset + code_size);
#endif
    if (code_size != 0 && mprotect(start + code_offset, code_size, PROT_READ | PROT_EXEC) != 0) return false;
#endif
    if (constants_size != 0 && mprotect(start + constants_offset, constants_size, PROT_READ) != 0) return false;
    return true;
}

void kova_hosted_unmap(uint64_t base, uint64_t size) {
#ifdef __APPLE__
    pthread_jit_write_protect_np(1);
#endif
    munmap((void *)(uintptr_t)base, size);
}

size_t kova_hosted_exe(uint8_t *out, size_t out_len) {
#ifdef __linux__
    const ssize_t n = readlink("/proc/self/exe", (char *)out, out_len);
    if (n < 0) return 0;
    return (size_t)n;
#else
    return kova_host_self(out, out_len);
#endif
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

#ifdef __linux__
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

static bool kova_hosted_find_code(uint64_t address) {
    struct kova_hosted_search search = {address};
    return dl_iterate_phdr(kova_hosted_each, &search) != 0;
}
#else
static bool kova_hosted_find_code(uint64_t address) {
    // dladdr supplies the Mach-O header; __TEXT's preferred address gives the slide,
    // including for an image from the shared cache.
    Dl_info info;
    if (!dladdr((void *)(uintptr_t)address, &info)) return false;
    const struct mach_header_64 *header = info.dli_fbase;
    if (header->magic != MH_MAGIC_64) return false;
    const uint8_t *commands = (const uint8_t *)(header + 1);
    const uint8_t *at = commands;
    uint64_t slide = 0;
    bool found_text = false;
    size_t count = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const void *)at;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)at;
            if (strncmp(seg->segname, "__TEXT", sizeof seg->segname) == 0) {
                slide = (uintptr_t)header - seg->vmaddr;
                found_text = true;
            }
            if (seg->initprot & VM_PROT_EXECUTE) count++;
        }
        at += cmd->cmdsize;
    }
    if (!found_text) return false;
    const bool keep = kova_hosted_room(count);
    bool holds = false;
    at = commands;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *cmd = (const void *)at;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)at;
            if (seg->initprot & VM_PROT_EXECUTE) {
                const uint64_t start = slide + seg->vmaddr;
                holds = holds || address - start < seg->vmsize;
                if (keep) {
                    kova_hosted_code[kova_hosted_code_len][0] = start;
                    kova_hosted_code[kova_hosted_code_len++][1] = seg->vmsize;
                }
            }
        }
        at += cmd->cmdsize;
    }
    return holds;
}
#endif

bool kova_hosted_in_code(uint64_t address) {
    for (size_t i = 0; i < kova_hosted_code_len; i++)
        if (address - kova_hosted_code[i][0] < kova_hosted_code[i][1]) return true;
    return kova_hosted_find_code(address);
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

bool kova_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool need_simulated) {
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
    if (need_simulated) {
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

_Noreturn void kova_hosted_run_test(uint64_t entry, uint64_t seed, bool simulated, bool has_note, const uint8_t *note,
                                    size_t note_len, const uint8_t *testdata, size_t testdata_len) {
    kova_hosted_begin(true, has_note ? kova_hosted_string(note, note_len) : NULL);
    if (kova_hosted_rt.start_test_hash != NULL) kova_hosted_rt.start_test_hash(seed);
    bool entered = true;
    if (simulated) {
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

// ---- a loaded helper's fork and socket operations ----

bool kova_hosted_single_thread(void) {
#ifdef __APPLE__
    struct proc_taskinfo info;
    return proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, sizeof info) == sizeof info && info.pti_threadnum == 1;
#else
    char buf[1024];
    const int fd = open("/proc/self/stat", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    const ssize_t n = read(fd, buf, sizeof buf - 1);
    close(fd);
    if (n <= 0) return false;
    buf[n] = '\0';
    // num_threads is the 18th field after comm's closing paren.
    char *at = strrchr(buf, ')');
    if (at == NULL) return false;
    for (int i = 0; i < 18; i++, at++) {
        at = strchr(at, ' ');
        if (at == NULL) return false;
    }
    return at[0] == '1' && at[1] == ' ';
#endif
}

int32_t kova_hosted_fork(void) {
    errno = 0;
    return fork();
}

bool kova_hosted_server_socket(int32_t sock) {
#ifdef __APPLE__
    const int on = 1;
    return setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) == 0;
#else
    (void)sock;
    return true;
#endif
}

size_t kova_hosted_forked_capacity(void) {
    // Length prefix, root, two optional paths with length and NUL, capability, seed, backend.
    return 4 + 4 + 2 * (4 + PATH_MAX + 1) + 1 + 8 + 1;
}

union StreamRights {
    struct cmsghdr align;
    uint8_t bytes[CMSG_SPACE(2 * sizeof(int))];
};

// Redirection in the child must not replace a descriptor it needs after exec.
static int above_stdio(int fd) {
    if (fd > STDERR_FILENO) return fd;
    const int copy = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    const int err = errno;
    close(fd);
    return copy < 0 ? -err : copy;
}

#ifdef __APPLE__
// macOS has no sealed memory file: a file only its holders can reach, as its name is gone.
static int unlinked_file(void) {
    const char *dir = getenv("TMPDIR");
    if (dir == NULL || *dir == 0) dir = "/tmp";
    char path[PATH_MAX];
    const int n = snprintf(path, sizeof path, "%s/kova-image-XXXXXXXX", dir);
    if (n < 0 || (size_t)n >= sizeof path) return -ENAMETOOLONG;
    const int fd = mkostemp(path, O_CLOEXEC);
    if (fd < 0) return -errno;
    unlink(path);
    return fd;
}
#endif

int32_t kova_hosted_private_file(bool report) {
#ifdef __linux__
    const int fd = memfd_create(report ? "kova-helper-status" : "kova-image", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    return fd < 0 ? -errno : above_stdio(fd);
#else
    (void)report;
    const int fd = unlinked_file();
    return fd < 0 ? fd : above_stdio(fd);
#endif
}

bool kova_hosted_seal(int32_t fd, bool report) {
#ifdef __linux__
    const int seals = F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_SEAL | (report ? 0 : F_SEAL_WRITE);
    return fcntl(fd, F_ADD_SEALS, seals) == 0;
#else
    return !report || ftruncate(fd, KOVA_HOST_REPORT_SIZE) == 0;
#endif
}

bool kova_hosted_socket_pair(int32_t *pair) {
    int sockets[2];
#ifdef __linux__
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sockets) != 0) return false;
#else
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0) return false;
    if (fcntl(sockets[0], F_SETFD, FD_CLOEXEC) != 0 || fcntl(sockets[1], F_SETFD, FD_CLOEXEC) != 0 ||
        !kova_hosted_server_socket(sockets[0])) {
        close(sockets[0]);
        close(sockets[1]);
        return false;
    }
#endif
    for (int i = 0; i < 2; ++i) {
        sockets[i] = above_stdio(sockets[i]);
        if (sockets[i] < 0) {
            close(sockets[1 - i]);
            return false;
        }
    }
    memcpy(pair, sockets, sizeof sockets);
    return true;
}

int64_t kova_hosted_send_rights(int32_t socket, const uint8_t *bytes, size_t len, const int32_t *streams, size_t count) {
    struct iovec iov = {.iov_base = (void *)bytes, .iov_len = len};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1};
    union StreamRights control = {0};
    if (count != 0) {
        if (count != 2) return -EINVAL;
        msg.msg_control = control.bytes;
        msg.msg_controllen = sizeof control.bytes;
        struct cmsghdr *head = CMSG_FIRSTHDR(&msg);
        head->cmsg_level = SOL_SOCKET;
        head->cmsg_type = SCM_RIGHTS;
        head->cmsg_len = CMSG_LEN(2 * sizeof(int));
        memcpy(CMSG_DATA(head), streams, 2 * sizeof(int));
    }
#ifdef __linux__
    const int flags = MSG_NOSIGNAL;
#else
    // The socket has `SO_NOSIGPIPE` (`kova_hosted_socket_pair`).
    const int flags = 0;
#endif
    const ssize_t n = sendmsg(socket, &msg, flags);
    return n < 0 ? -errno : n;
}

int32_t kova_hosted_receive_test(int32_t sock, uint8_t *buf, size_t capacity, int32_t *streams) {
    union StreamRights control;
    struct iovec iov = {.iov_base = buf, .iov_len = capacity};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.bytes, .msg_controllen = sizeof control.bytes};
    ssize_t n;
#ifdef __linux__
    const int flags = MSG_CMSG_CLOEXEC;
#else
    const int flags = 0;
#endif
    do n = recvmsg(sock, &msg, flags); while (n < 0 && errno == EINTR);
    if (n <= 0 || (msg.msg_flags & MSG_CTRUNC)) return -1;
    const struct cmsghdr *head = CMSG_FIRSTHDR(&msg);
    if (head == NULL || head->cmsg_level != SOL_SOCKET || head->cmsg_type != SCM_RIGHTS ||
        head->cmsg_len != CMSG_LEN(2 * sizeof(int))) return -1;
    memcpy(streams, CMSG_DATA(head), 2 * sizeof(int));
    size_t got = (size_t)n;
    size_t end = 4;
    for (;;) {
        while (got < end) {
            n = read(sock, buf + got, end - got);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return -1;
            got += (size_t)n;
        }
        const uint32_t len = buf[0] | (uint32_t)buf[1] << 8 | (uint32_t)buf[2] << 16 | (uint32_t)buf[3] << 24;
        if (len > capacity - 4 || got > 4 + (size_t)len) return -1;
        end = 4 + (size_t)len;
        if (got == end) {
            memmove(buf, buf + 4, len);
            return (int32_t)len;
        }
    }
}

static bool kova_hosted_send(int sock, const void *data, size_t len) {
    const uint8_t *bytes = data;
#ifdef __linux__
    const int flags = MSG_NOSIGNAL;
#else
    const int flags = 0;
#endif
    while (len != 0) {
        const ssize_t n = send(sock, bytes, len, flags);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        bytes += n;
        len -= (size_t)n;
    }
    return true;
}

bool kova_hosted_started(int32_t sock, int32_t pid) {
    return kova_hosted_send(sock, &pid, sizeof pid);
}

bool kova_hosted_ended(int32_t sock, int32_t status, uint8_t setup) {
    const struct { int32_t status; uint8_t setup, pad[3]; } reply = {status, setup, {0, 0, 0}};
    return kova_hosted_send(sock, &reply, sizeof reply);
}

// Shared only between this server and its current test. The child unmaps it before entry.
static volatile uint8_t *forked_setup;

bool kova_hosted_make_test_report(void) {
    void *at = mmap(NULL, 1, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (at == MAP_FAILED) return false;
    forked_setup = at;
    return true;
}

uint8_t kova_hosted_read_test_report(void) {
    const uint8_t setup = *forked_setup;
    munmap((void *)forked_setup, 1);
    forked_setup = NULL;
    return setup;
}

void kova_hosted_ready_test(uint8_t setup) {
    *forked_setup = setup;
    kova_hosted_read_test_report();
}

bool kova_hosted_test_streams(const int32_t *streams) {
    return dup2(streams[0], STDOUT_FILENO) >= 0 && dup2(streams[1], STDERR_FILENO) >= 0;
}

void kova_hosted_execute_mode(void) {
#ifdef __APPLE__
    pthread_jit_write_protect_np(1);
#endif
}
