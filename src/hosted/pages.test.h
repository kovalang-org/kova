// Only the mapping tests call these. Query the kernel, not the loader's planned permissions.
#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/mach_vm.h>
#else
#include <stdio.h>
#endif

// Read = 1, write = 2, execute = 4 (Mach's VM_PROT bits).
static inline int32_t kovac_test_protection(uint64_t address) {
#ifdef __APPLE__
    mach_vm_address_t at = address;
    mach_vm_size_t size;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t result = mach_vm_region(mach_task_self(), &at, &size, VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    return result == KERN_SUCCESS && at <= address ? info.protection : -1;
#else
    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) return -1;
    int32_t bits = -1;
    char line[256], r, w, x;
    unsigned long lo, hi;
    while (fgets(line, sizeof line, maps)) {
        if (sscanf(line, "%lx-%lx %c%c%c", &lo, &hi, &r, &w, &x) == 5 && lo <= address && address < hi) {
            bits = (r == 'r') | ((w == 'w') << 1) | ((x == 'x') << 2);
            break;
        }
    }
    fclose(maps);
    return bits;
#endif
}

static inline uint8_t kovac_test_read_byte(uint64_t entry) {
    return ((uint8_t (*)(void))(uintptr_t)entry)();
}

static inline bool kovac_test_zero_fill(uint64_t address) {
    volatile uint8_t *data = (volatile uint8_t *)(uintptr_t)address;
    for (int i = 0; i < 16; i++) if (data[i] != 0) return false;
    data[0] = 7;
    return data[0] == 7;
}
