// Over 100 ms, CPU 0 runs ordinary work, CPU 2 niced work and CPU 3 the build in the kernel.
// CPU 1 is outside the affinity mask.
#include "host.c"

static const char *const readings[2] = {
    "cpu  400 400 400 400 0 0 0 0 0 0\n"
    "cpu0 100 100 100 100 0 0 0 0 0 0\ncpu1 100 100 100 100 0 0 0 0 0 0\n"
    "cpu2 100 100 100 100 0 0 0 0 0 0\ncpu3 100 100 100 100 0 0 0 0 0 0\n",
    "cpu  420 410 410 400 0 0 0 0 0 0\n"
    "cpu0 110 100 100 100 0 0 0 0 0 0\ncpu1 110 100 100 100 0 0 0 0 0 0\n"
    "cpu2 100 110 100 100 0 0 0 0 0 0\ncpu3 100 100 110 100 0 0 0 0 0 0\n",
};

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    uint64_t previous[4] = {0}, cores[4] = {0, 0, 2, 2}, busy[2], core_busy = 0;
    for (int i = 0; i < 2; i++) {
        cpu_set_t mask;
        CPU_ZERO(&mask);
        CPU_SET(0, &mask);
        CPU_SET(2, &mask);
        CPU_SET(3, &mask);
        uint64_t most[4] = {0};
        FILE *f = fmemopen((void *)readings[i], strlen(readings[i]), "r");
        if (!f || !host_busy(f, atoi(argv[1]), &mask, sizeof mask, 100, previous, cores, most,
                             &busy[i], &core_busy)) return 2;
        fclose(f);
    }
    // CPUs 2 and 3 share a core, so niced work there adds nothing to the build's own 100 ms.
    if (core_busy != 200000) return 3;
    printf("%llu", (unsigned long long)(busy[1] - busy[0]));
    return 0;
}
