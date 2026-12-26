// Put the real cache one slot from full without depending on the process's loaded objects.
#include "hosted.c"

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    void *runtime = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!runtime) return 2;
    kovac_hosted_code_len = 31;
    const char *names[] = {"memcpy", "kova_panic", "kova_start"};
    for (size_t i = 0; i < 3; i++) {
        void *code = dlsym(runtime, names[i]);
        if (!code || !kovac_hosted_in_code((uintptr_t)code)) return 3;
    }
    void *data = dlsym(runtime, "kova_testing");
    if (!data || kovac_hosted_in_code((uintptr_t)data)) return 4;
    if (kovac_hosted_code_len == 0 || kovac_hosted_code_len >= 31) return 5;
    return 0;
}
