// A reading is five values (physical cores, quota, busy microseconds, busy microseconds of cores,
// whether nice time counts) and then three per logical CPU.
enum { LOAD_CORES, LOAD_QUOTA, LOAD_BUSY, LOAD_CORE_BUSY, LOAD_NICE, LOAD_CPUS };

// Only the CPUs this thread can run on. `cores` gets the core of each. A sibling set's first CPU
// names the physical core even when that first CPU isn't in the affinity mask.
static bool host_capacity(cpu_set_t *mask, size_t bytes, size_t n, uint64_t *out,
                          uint64_t *cores) {
    cpu_set_t *seen = CPU_ALLOC(n);
    if (!seen) return false;
    CPU_ZERO_S(bytes, seen);
    bool ok = true;
    int left = CPU_COUNT_S(bytes, mask);
    for (size_t i = 0; i < n; i++) {
        bool allowed = CPU_ISSET_S(i, bytes, mask);
        if (out[0] && allowed != (out[LOAD_CPUS + i] != 0)) {
            ok = false;
            break;
        }
        if (!allowed) continue;
        left--;
        char path[128];
        snprintf(path, sizeof path, "/sys/devices/system/cpu/cpu%zu/topology/thread_siblings_list", i);
        FILE *f = fopen(path, "re");
        size_t first;
        ok = f && fscanf(f, "%zu", &first) == 1 && first < n;
        if (f) fclose(f);
        if (!ok) break;
        cores[i] = first;
        CPU_SET_S(first, bytes, seen);
    }
    out[0] = CPU_COUNT_S(bytes, seen);
    CPU_FREE(seen);
    // A sparse mask can extend past n into CPU_ALLOC_SIZE's padding.
    return ok && !left && out[0];
}

// A service can have no quota itself and still share its parent's quota.
static bool host_quota(uint64_t *limit) {
    char path[PATH_MAX] = "/sys/fs/cgroup";
    // A subtree mounted as the root hides ancestor quotas. Only the
    // kernfs root (inode 1) exposes the whole hierarchy.
    struct stat root;
    struct statfs fs;
    if (statfs(path, &fs) || fs.f_type != CGROUP2_SUPER_MAGIC ||
        stat(path, &root) || root.st_ino != 1) return false;
    char *group = path + strlen(path);
    FILE *f = fopen("/proc/self/cgroup", "re");
    if (!f) return false;
    bool ok = fgets(group, sizeof path - strlen(path) - 10, f) && !strncmp(group, "0::/", 4)
        && fgetc(f) == EOF && !ferror(f);
    fclose(f);
    if (!ok || !strchr(group, '\n') || strstr(group, "/..")) return false;
    group[strcspn(group, "\n")] = 0;
    memmove(group, group + 3, strlen(group + 3) + 1);
    // The true root has no cpu.max.
    if (!group[1]) *group = 0;
    while (*group) {
        char *end = path + strlen(path);
        strcpy(end, "/cpu.max");
        f = fopen(path, "re");
        if (!f) return false;
        unsigned long long quota, period;
        if (fscanf(f, "%llu %llu", &quota, &period) == 2 && period) {
            if (quota / period < *limit) *limit = quota / period;
        } else {
            rewind(f);
            ok = fscanf(f, "max %llu", &period) == 1 && period;
        }
        fclose(f);
        if (!ok) return false;
        *end = 0;
        *strrchr(path, '/') = 0;
    }
    return true;
}

size_t kovac_host_load_size(void) {
    long n = sysconf(_SC_NPROCESSORS_CONF);
    return n > 0 ? LOAD_CPUS + 3 * (size_t)n : 0;
}

// Busy microseconds of the CPUs in `mask`, which it empties. At normal priority or above, leave out
// user time at positive nice values. The kernel combines those values in one column, so a build
// with a positive nice value counts the whole column as busy.
//
// `core_busy` grows by the busier sibling's time of each core since the last reading: two busy
// siblings take one core, not two. `most` is scratch.
static bool host_busy(FILE *f, int own_nice, cpu_set_t *mask, size_t bytes, long hz,
                      uint64_t *previous, const uint64_t *cores,
                      uint64_t *most, uint64_t *out, uint64_t *core_busy) {
    char line[512];
    __uint128_t busy = 0, shared = 0;
    int left = CPU_COUNT_S(bytes, mask);
    while (left && fgets(line, sizeof line, f)) {
        size_t cpu;
        if (strncmp(line, "cpu", 3) || line[3] == ' ' || sscanf(line + 3, "%zu", &cpu) != 1 ||
            !CPU_ISSET_S(cpu, bytes, mask)) continue;
        unsigned long long user, nice, system, irq, softirq, steal;
        if (sscanf(line, "%*s %llu %llu %llu %*s %*s %llu %llu %llu",
                   &user, &nice, &system, &irq, &softirq, &steal) != 6) break;
        // One more than the counter distinguishes an idle CPU from an
        // absent one. A reset must not cancel out another CPU's work.
        __uint128_t ticks = (__uint128_t)user + system + irq + softirq + steal;
        if (own_nice > 0) ticks += nice;
        if (ticks >= UINT64_MAX || ticks + 1 < previous[cpu]) break;
        uint64_t spent = previous[cpu] ? ticks + 1 - previous[cpu] : 0;
        if (spent > most[cores[cpu]]) {
            shared += spent - most[cores[cpu]];
            most[cores[cpu]] = spent;
        }
        previous[cpu] = ticks + 1;
        busy += ticks;
        CPU_CLR_S(cpu, bytes, mask);
        left--;
    }
    busy = busy * 1000000 / hz;
    if (left || busy > UINT64_MAX) return false;
    *out = busy;
    *core_busy += shared * 1000000 / hz;
    return true;
}

bool kovac_host_load(uint64_t *out, size_t len) {
    long hz = sysconf(_SC_CLK_TCK);
    if (hz <= 0 || len <= LOAD_CPUS) return false;
    errno = 0;
    int own_nice = getpriority(PRIO_PROCESS, 0);
    if (own_nice == -1 && errno) return false;
    // Across a change of columns we'd count or discard nice time since boot.
    if (out[0] && out[LOAD_NICE] != (own_nice > 0)) return false;
    out[LOAD_NICE] = own_nice > 0;
    size_t n = (len - LOAD_CPUS) / 3, bytes = CPU_ALLOC_SIZE(n);
    uint64_t *previous = out + LOAD_CPUS, *cores = previous + n, *most = cores + n;
    memset(most, 0, n * sizeof *most);
    cpu_set_t *mask = CPU_ALLOC(n);
    if (!mask) return false;
    bool ok = sched_getaffinity(0, bytes, mask) == 0 && host_capacity(mask, bytes, n, out, cores);
    out[LOAD_QUOTA] = out[LOAD_CORES];
    FILE *f = ok && host_quota(out + LOAD_QUOTA) ? fopen("/proc/stat", "re") : NULL;
    if (!f) {
        CPU_FREE(mask);
        return false;
    }
    ok = host_busy(f, own_nice, mask, bytes, hz, previous, cores, most, out + LOAD_BUSY,
                   out + LOAD_CORE_BUSY);
    fclose(f);
    CPU_FREE(mask);
    return ok;
}
