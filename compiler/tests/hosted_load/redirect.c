// Preloaded into the installed compiler. Only a hosted helper's posix_spawn is intercepted.
// Every spawn gets its own directory under KEEP: the actual request, the helper's placement
// and (for the port) its acknowledgment. For a substituted request, also keep the setup byte.
// SEND names the replacement request; HELPER names the port executable. Neither these
// controls nor LD_PRELOAD follow the helper into its new process.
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

// Put path's bytes at the image descriptor's number, keeping its seals and spawn actions.
static void substitute(int image, const char *path) {
    const int in = open(path, O_RDONLY | O_CLOEXEC);
    if (in < 0) fail("redirect: open replacement");
    const int seals = fcntl(image, F_GET_SEALS);
    if (seals < 0) fail("redirect: read image seals");
    const int file = memfd_create("kova-image", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (file < 0) fail("redirect: replacement memfd");
    copy(in, file);
    close(in);
    if (fcntl(file, F_ADD_SEALS, seals) < 0) fail("redirect: seal replacement");
    if (dup3(file, image, O_CLOEXEC) < 0) fail("redirect: substitute image");
    close(file);
}

// Controls are single program helpers that refuse before user code. Read their report after
// exit, without reaping the helper; the launcher still waits and interprets the byte itself.
static void keep_setup(pid_t pid, int report, const char *dir) {
    siginfo_t info;
    while (waitid(P_PID, pid, &info, WEXITED | WNOWAIT) < 0) {
        if (errno != EINTR) fail("redirect: wait for setup");
    }
    const int out = record(dir, "setup");
    copy(report, out);
    close(out);
}

int posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    const spawn_fn real = (spawn_fn)dlsym(RTLD_NEXT, "posix_spawn");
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
    if (sent != NULL) substitute(image, sent);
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
        if (!prefixed(envp[i], "LD_PRELOAD=") && !prefixed(envp[i], "KOVA_HOSTED_RECEIPT_") &&
            !prefixed(envp[i], PLACEMENT)) env[k++] = envp[i];
    }
    env[k] = placement;
    const int result = real(pid, helper != NULL ? helper : path, actions, attr, argv, env);
    if (result == 0 && sent != NULL) keep_setup(*pid, atoi(argv[4]), dir);
    free(env);
    free(placement);
    return result;
}
