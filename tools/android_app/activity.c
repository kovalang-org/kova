#include <android/native_activity.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "device.h"

#ifdef PHONE
#include <dirent.h>
#include <pthread.h>

static void *check(void *dir) {
    fprintf(stderr, "page size %ld\n", sysconf(_SC_PAGESIZE));
    const char *roots[] = {"/apex/com.android.conscrypt/cacerts", "/system/etc/security/cacerts"};
    for (int i = 0; i < 2; i++) {
        DIR *d = opendir(roots[i]);
        int count = 0;
        if (d) {
            struct dirent *entry;
            while ((entry = readdir(d))) count += entry->d_name[0] != '.';
            closedir(d);
        }
        fprintf(stderr, "%s entries %d\n", roots[i], count);
    }
    const char *url = "https://example.com/";
    fprintf(stderr, "HTTPS %u\n", https_read(url, strlen(url)));
    fflush(stderr);
    device_check(dir, strlen(dir));
    return NULL;
}
#endif

void ANativeActivity_onCreate(ANativeActivity *activity, void *state, size_t size) {
    const char *dir = activity->internalDataPath;
    if (chdir(dir) || !freopen("result", "w", stderr)) return;
#ifdef PHONE
    pthread_t worker;
    if (pthread_create(&worker, NULL, check, strdup(dir)) == 0) pthread_detach(worker);
#else
    device_check(dir, strlen(dir));
#endif
}
