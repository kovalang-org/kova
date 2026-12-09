#include <dirent.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Whether the thread the runtime reads signals on, `kova-signals`, blocks every signal a stop
// can hold, as `/proc` shows its mask: 1 to 31 but SIGKILL and SIGSTOP, and 35 to 64. -1 while
// no thread has that name yet, as the thread names itself once it runs.
static inline int signal_thread_blocks_all(void) {
    uint64_t want = 0;
    for (int sig = 1; sig <= 64; sig++) {
        if (sig != SIGKILL && sig != SIGSTOP && (sig < 32 || sig > 34)) want |= UINT64_C(1) << (sig - 1);
    }
    DIR *tasks = opendir("/proc/self/task");
    if (tasks == NULL) return 0;
    int found = 0;
    bool blocked = true;
    for (struct dirent *t; (t = readdir(tasks)) != NULL;) {
        if (t->d_name[0] == '.') continue;
        char path[64], line[128];
        snprintf(path, sizeof path, "/proc/self/task/%s/comm", t->d_name);
        FILE *f = fopen(path, "r");
        if (f == NULL) continue;
        const bool named = fgets(line, sizeof line, f) != NULL && strcmp(line, "kova-signals\n") == 0;
        fclose(f);
        if (!named) continue;
        found++;
        snprintf(path, sizeof path, "/proc/self/task/%s/status", t->d_name);
        f = fopen(path, "r");
        uint64_t mask = 0;
        while (f != NULL && fgets(line, sizeof line, f) != NULL) {
            if (strncmp(line, "SigBlk:", 7) == 0) mask = strtoull(line + 7, NULL, 16);
        }
        if (f != NULL) fclose(f);
        blocked = blocked && (mask & want) == want;
    }
    closedir(tasks);
    return found == 0 ? -1 : found == 1 && blocked;
}
