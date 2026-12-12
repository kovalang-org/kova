#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "c.h"

// The program's own export, which C calls by name: it takes no `io` here.
int32_t export_io_put(const char *path, size_t path_len, uint32_t n);

static char dir[4096];

static void *host(void *arg) {
    char path[4200];
    const int len = snprintf(path, sizeof path, "%s/t%u", dir, (unsigned)(uintptr_t)arg);
    for (uint32_t i = 0; i < 20; i++) {
        if (export_io_put(path, (size_t)len, i) != 0) return arg;
    }
    return NULL;
}

int run_hosts(const char *d, size_t d_len) {
    if (d_len >= sizeof dir) return 1;
    memcpy(dir, d, d_len);
    dir[d_len] = '\0';
    if (host((void *)1) != NULL) return 1;
    pthread_t threads[4];
    for (uintptr_t i = 0; i < 4; i++) {
        if (pthread_create(&threads[i], NULL, host, (void *)(i + 2)) != 0) return 1;
    }
    int failed = 0;
    for (int i = 0; i < 4; i++) {
        void *r;
        failed |= pthread_join(threads[i], &r) != 0 || r != NULL;
    }
    return failed;
}
