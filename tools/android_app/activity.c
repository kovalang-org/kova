#include <android/native_activity.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "device.h"

void ANativeActivity_onCreate(ANativeActivity *activity, void *state, size_t size) {
    const char *dir = activity->internalDataPath;
    if (chdir(dir) || !freopen("result", "w", stderr)) return;
    device_check(dir, strlen(dir));
}
