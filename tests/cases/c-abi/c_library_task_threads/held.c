#include <stdio.h>
#ifdef _WIN32
#include <windows.h>
#include <psapi.h>
#elif defined(__APPLE__)
#include <mach/mach.h>
#else
#include <unistd.h>
#endif

#include "c.h"

// The memory the process holds, in KiB: macOS's footprint, Linux's resident set.
uint64_t held_kib(void) {
#ifdef _WIN32
    PROCESS_MEMORY_COUNTERS usage;
    if (!K32GetProcessMemoryInfo(GetCurrentProcess(), &usage, sizeof usage)) abort();
    return usage.WorkingSetSize / 1024;
#elif defined(__APPLE__)
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint / 1024;
#else
    FILE *f = fopen("/proc/self/statm", "r");
    if (f == NULL) return 0;
    unsigned long size = 0, resident = 0;
    const int read = fscanf(f, "%lu %lu", &size, &resident);
    fclose(f);
    return read == 2 ? resident * (uint64_t)sysconf(_SC_PAGESIZE) / 1024 : 0;
#endif
}
