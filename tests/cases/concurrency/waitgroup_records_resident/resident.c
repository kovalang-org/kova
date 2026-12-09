#include "c.h"

#ifdef __APPLE__
#include <mach/mach.h>

int64_t resident_kb(void) {
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return (int64_t)(info.resident_size / 1024);
}
#else
int64_t resident_kb(void) { return -1; }
#endif
