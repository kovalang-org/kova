// Preloaded into the installed compiler. Only a hosted helper's posix_spawn is intercepted.
// Every spawn gets its own directory under KEEP: the actual request, the helper's placement
// and (for the port) its acknowledgment. For selected program rows, also keep the report.
// SEND names the replacement request; HELPER names the port executable. Neither these
// controls nor the interposer follow the helper into its new process.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#define PLACEMENT "KOVA_INTERNAL_IMAGE_PLACEMENT="

typedef int (*spawn_fn)(pid_t *, const char *, const posix_spawn_file_actions_t *, const posix_spawnattr_t *,
                        char *const[], char *const[]);

static _Noreturn void fail(const char *operation) {
    perror(operation);
    _exit(99);
}

static int prefixed(const char *entry, const char *prefix) {
    return strncmp(entry, prefix, strlen(prefix)) == 0;
}

static void write_all(int fd, const char *bytes, size_t len) {
    while (len != 0) {
        const ssize_t n = write(fd, bytes, len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) fail("redirect: write");
        bytes += n;
        len -= (size_t)n;
    }
}

static void copy(int in, int out) {
    char buf[65536];
    off_t at = 0;
    for (;;) {
        const ssize_t n = pread(in, buf, sizeof buf, at);
        if (n == 0) return;
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) fail("redirect: read");
        write_all(out, buf, (size_t)n);
        at += n;
    }
}

static int record(const char *dir, const char *name) {
    char *path;
    if (asprintf(&path, "%s/%s", dir, name) < 0) fail("redirect: record path");
    const int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    free(path);
    if (fd < 0) fail("redirect: open record");
    return fd;
}

// Put path's bytes at the image descriptor's number, preserving the spawn actions.
static void substitute(int image, const char *path, const char *dir) {
    const int in = open(path, O_RDONLY | O_CLOEXEC);
    if (in < 0) fail("redirect: open replacement");
#ifdef __linux__
    (void)dir;
    const int seals = fcntl(image, F_GET_SEALS);
    if (seals < 0) fail("redirect: read image seals");
    const int file = memfd_create("kova-image", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (file < 0) fail("redirect: replacement memfd");
#else
    char *temp;
    if (asprintf(&temp, "%s/image-XXXXXX", dir) < 0) fail("redirect: image path");
    const int file = mkstemp(temp);
    if (file < 0 || unlink(temp) != 0) fail("redirect: private replacement");
    free(temp);
#endif
    copy(in, file);
    close(in);
#ifdef __linux__
    if (fcntl(file, F_ADD_SEALS, seals) < 0) fail("redirect: seal replacement");
    if (dup3(file, image, O_CLOEXEC) < 0) fail("redirect: substitute image");
#else
    // Controls are single program spawns. Keep the same descriptor and its close-on-exec flag.
    if (dup2(file, image) < 0 || fcntl(image, F_SETFD, FD_CLOEXEC) < 0) fail("redirect: substitute image");
#endif
    close(file);
}

// Selected program rows inherit the outer capture streams, so waiting here can't fill a pipe
// the launcher must drain. Keep the report without reaping the helper.
static void keep_report(pid_t pid, int report, const char *dir) {
    siginfo_t info;
    while (waitid(P_PID, pid, &info, WEXITED | WNOWAIT) < 0) {
        if (errno != EINTR) fail("redirect: wait for setup");
    }
    const int out = record(dir, "report");
    copy(report, out);
    close(out);
}

#ifdef __APPLE__
#define redirect_spawn static int hosted_spawn
#else
#define redirect_spawn int posix_spawn
#endif

redirect_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
#ifdef __APPLE__
    const spawn_fn real = posix_spawn;
#else
    const spawn_fn real = (spawn_fn)dlsym(RTLD_NEXT, "posix_spawn");
#endif
    const char *keep = getenv("KOVA_HOSTED_RECEIPT_KEEP");
    if (keep == NULL || argv == NULL || argv[0] == NULL || argv[1] == NULL ||
        strcmp(argv[1], "--internal-native-helper") != 0 || argv[2] == NULL || argv[3] == NULL || argv[4] == NULL)
        return real(pid, path, actions, attr, argv, envp);

    char *placement;
    if (asprintf(&placement, PLACEMENT "%s/spawn-XXXXXX", keep) < 0) fail("redirect: placement path");
    char *dir = placement + sizeof(PLACEMENT) - 1;
    if (mkdtemp(dir) == NULL) fail("redirect: spawn directory");
    const int image = atoi(argv[3]);
    const char *sent = getenv("KOVA_HOSTED_RECEIPT_SEND");
    if (sent != NULL) substitute(image, sent, dir);
    const int out = record(dir, "request");
    copy(image, out);
    close(out);

    const char *helper = getenv("KOVA_HOSTED_RECEIPT_HELPER");
    size_t count = 0;
    while (envp[count] != NULL) count++;
    char **env = calloc(count + 2, sizeof *env);
    if (env == NULL) fail("redirect: helper environment");
    size_t k = 0;
    for (size_t i = 0; i < count; i++) {
        if (!prefixed(envp[i], "LD_PRELOAD=") && !prefixed(envp[i], "DYLD_INSERT_LIBRARIES=") &&
            !prefixed(envp[i], "KOVA_HOSTED_RECEIPT_") &&
            !prefixed(envp[i], PLACEMENT)) env[k++] = envp[i];
    }
    env[k] = placement;
    const int result = real(pid, helper != NULL ? helper : path, actions, attr, argv, env);
    if (result == 0 && (sent != NULL || getenv("KOVA_HOSTED_RECEIPT_REPORT") != NULL))
        keep_report(*pid, atoi(argv[4]), dir);
    free(env);
    free(placement);
    return result;
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct { spawn_fn replacement, original; } interpose = {hosted_spawn, posix_spawn};
#endif
