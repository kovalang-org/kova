// What this process was started as and with (`host.h`), and its command words.
#include <string.h>

#define NATIVE_HELPER "--internal-native-helper"

#ifndef KOVA_HOST_LAUNCH_AT_FIRST
#define KOVA_HOST_LAUNCH_AT_FIRST -1
#endif

// Taken before the runtime starts, by a constructor of the system's: `status` stays -1 for a process
// that takes none. `fds` are the inherited descriptors that stay open across exec, ascending.
static struct {
    int32_t status;
    uint8_t mask;
    int32_t *fds;
    size_t count;
} kovac_host_launch = {KOVA_HOST_LAUNCH_AT_FIRST, 0, NULL, 0};

static bool kovac_host_starts_programs(const char *command) {
    return strcmp(command, "run") == 0 || strcmp(command, "test") == 0 ||
           strcmp(command, "--internal-llvm-tests") == 0;
}

static bool kovac_host_helper(const char *command) {
    return strcmp(command, "--internal-exec-file") == 0 || strcmp(command, "--internal-exec-qemu") == 0 ||
           strcmp(command, NATIVE_HELPER) == 0 || strcmp(command, "--internal-parent-guard") == 0;
}

static int32_t creation_mask = -1;

int32_t kovac_host_creation_mask(void) {
    return creation_mask;
}

int32_t kovac_host_launch_status(void) {
    return kovac_host_launch.status;
}

uint8_t kovac_host_launch_mask(void) {
    return kovac_host_launch.mask;
}

size_t kovac_host_launch_fd_count(void) {
    return kovac_host_launch.count;
}

int32_t kovac_host_launch_fd(size_t i) {
    return i < kovac_host_launch.count ? kovac_host_launch.fds[i] : -1;
}

// The system linker copies this reservation verbatim. Volatile keeps C
// from substituting the initial zeros for the post-link contents.
// ELF and Mach-O preserve this alignment in the linked file. The driver
// probes only these offsets, rather than searching the whole executable.
static const volatile struct {
    uint8_t tag[32], id[64];
} compiler_slot __attribute__((aligned(4096))) = {"Kova:compiler:v1Kova:content-id:", {0}};

void kovac_host_compiler_slot(uint8_t *out) {
    const volatile uint8_t *slot = (const volatile uint8_t *)&compiler_slot;
    for (size_t i = 0; i < sizeof compiler_slot; i++) out[i] = slot[i];
}
