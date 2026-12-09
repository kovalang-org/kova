#include "layout.h"

ENTRY(os_process_start);
ENTRY(os_process_output);
ENTRY(os_child_drop);
ENTRY(os_env);

int main(int argc, char **argv) {
    // The shell may have left SIGCHLD ignored. Kova must restore it before
    // waiting for the child; libc has already set up our argv and environ.
    if (signal(SIGCHLD, SIG_IGN) == SIG_ERR) return 4;
    rt_start();
    struct sigaction a;
    stack_t alt;
    if (sigaction(SIGPIPE, NULL, &a) != 0 || a.sa_handler != SIG_IGN ||
        sigaction(SIGCHLD, NULL, &a) != 0 || a.sa_handler != SIG_DFL ||
        sigaction(SIGSEGV, NULL, &a) != 0 || (a.sa_flags & SA_ONSTACK) == 0 ||
        sigaltstack(NULL, &alt) != 0 || (alt.ss_flags & SS_DISABLE) != 0) return 5;
    kova_string env = rt_os_env(TEXT("KOVA_STATIC_TEST"), SITE);
    const bool env_ok = kova_eq_string(env, TEXT("inherited"));
    kova_drop_string(&env);
    if (!env_ok) return 6;
    if (argc == 2 && strcmp(argv[1], "child") == 0) {
        char cwd[2];
        if (getcwd(cwd, sizeof cwd) == NULL || strcmp(cwd, "/") != 0) return 1;
        puts("spawned");
        fputs("child stderr\n", stderr);
        return 19;
    }
    kova_string program = {(const uint8_t *)argv[0], strlen(argv[0]), 0};
    kova_string arg = TEXT("child"), out = {0}, err = {0};
    uint8_t failure, signum;
    uint32_t code;
    void *child = rt_os_process_start(NULL, program, &arg, 1, NULL, 0, NULL, 0,
        true, TEXT("/"), true, 0, -1, NULL, 0, -3, -3, &failure, SITE);
    if (child == NULL || failure != 0) return 2;
    failure = rt_os_process_output(NULL, NULL, child, &code, &signum, &out, &err, SITE);
    rt_os_child_drop(NULL, child, SITE);
    const bool ok = failure == 0 && code == 19 && signum == 0 &&
        kova_eq_string(out, TEXT("spawned\n")) && kova_eq_string(err, TEXT("child stderr\n"));
    kova_drop_string(&out);
    kova_drop_string(&err);
    return ok ? 0 : 3;
}
