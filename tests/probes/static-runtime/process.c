#include "layout.h"

ENTRY(native_os_process_start_ref);
ENTRY(os_process_output);
ENTRY(os_child_drop);
ENTRY(native_os_env_into);

int main(int argc, char **argv) {
    // The shell may have left SIGCHLD ignored. Kova must restore it before
    // waiting for the child; libc has already set up our argv and environ.
    if (signal(SIGCHLD, SIG_IGN) == SIG_ERR) return 4;
    struct sigaction a;
    if (sigaction(SIGPIPE, NULL, &a) != 0) return 4;
    const bool pipe_default = a.sa_handler == SIG_DFL;
    rt_start();
    stack_t alt;
    // SIGPIPE caught by a handler of the runtime's, neither ignored nor the default.
    if (sigaction(SIGPIPE, NULL, &a) != 0 || a.sa_handler == SIG_IGN || a.sa_handler == SIG_DFL ||
        sigaction(SIGCHLD, NULL, &a) != 0 || a.sa_handler != SIG_DFL ||
        sigaction(SIGSEGV, NULL, &a) != 0 || (a.sa_flags & SA_ONSTACK) == 0 ||
        sigaltstack(NULL, &alt) != 0 || (alt.ss_flags & SS_DISABLE) != 0) return 5;
    kova_string env;
    rt_native_os_env_into(&env, &TEXT("KOVA_STATIC_TEST"), SITE);
    const bool env_ok = kova_eq_string(env, TEXT("inherited"));
    kova_drop_string(&env);
    if (!env_ok) return 6;
    if (argc == 2 && strcmp(argv[1], "child") == 0) {
        char cwd[2];
        if (getcwd(cwd, sizeof cwd) == NULL || strcmp(cwd, "/") != 0) return 1;
        // The parent catches SIGPIPE, so exec gave this child the default.
        if (!pipe_default) return 1;
        puts("spawned");
        fputs("child stderr\n", stderr);
        return 19;
    }
    kova_string program = {(const uint8_t *)argv[0], strlen(argv[0]), 0};
    kova_string arg = TEXT("child"), out = {0}, err = {0};
    uint8_t failure, signum;
    uint32_t code;
    const struct kova_native_strings args = {&arg, 1}, none = {NULL, 0};
    void *child = rt_native_os_process_start_ref(NULL, &program, &args, &none, &none,
        true, &TEXT("/"), true, 0, -1, &(struct kova_native_bytes){NULL, 0}, -3, -3, &failure, SITE);
    if (child == NULL || failure != 0) return 2;
    failure = rt_os_process_output(NULL, NULL, child, &code, &signum, &out, &err, SITE);
    rt_os_child_drop(NULL, child, SITE);
    const bool ok = failure == 0 && code == 19 && signum == 0 &&
        kova_eq_string(out, TEXT("spawned\n")) && kova_eq_string(err, TEXT("child stderr\n"));
    kova_drop_string(&out);
    kova_drop_string(&err);
    return ok ? 0 : 3;
}
