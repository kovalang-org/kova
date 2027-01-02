// Mach reports cumulative ticks per logical CPU, including efficiency
// cores. Count all of their work, even when we budget only faster cores.
static int host_cpu_count(const char *name) {
    int value;
    size_t size = sizeof value;
    return sysctlbyname(name, &value, &size, NULL, 0) == 0 && size == sizeof value ? value : 0;
}

size_t kovac_host_load_size(void) {
    int n = host_cpu_count("hw.logicalcpu");
    return n > 0 ? 4 + (size_t)n : 0;
}

bool kovac_host_load(uint64_t *out, size_t len) {
    int cores = host_cpu_count("hw.perflevel0.physicalcpu");
    long hz = sysconf(_SC_CLK_TCK);
    // Mach lists processors, not necessarily just the ones still enabled.
    if (cores <= 0 || hz <= 0 || len <= 4 || (size_t)cores > len - 4 ||
        len != kovac_host_load_size()) return false;
    natural_t n;
    processor_info_array_t info;
    mach_msg_type_number_t count;
    mach_port_t host = mach_host_self();
    kern_return_t result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &n, &info, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return false;
    bool ok = n == len - 4 && count == (size_t)n * PROCESSOR_CPU_LOAD_INFO_COUNT;
    processor_cpu_load_info_t cpus = (processor_cpu_load_info_t)info;
    uint64_t busy = 0;
    for (size_t i = 0; ok && i < n; i++) {
        natural_t *t = cpus[i].cpu_ticks;
        uint64_t ticks = (uint64_t)t[CPU_STATE_USER] + t[CPU_STATE_NICE] + t[CPU_STATE_SYSTEM];
        // A 32-bit tick counter wrapping during the sample also fails closed.
        ok = ticks >= out[4 + i];
        out[4 + i] = ticks;
        busy += ticks;
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, (vm_size_t)count * sizeof *info);
    if (!ok || busy > UINT64_MAX / 1000000) return false;
    out[0] = out[1] = cores;
    // One thread per core.
    out[2] = out[3] = busy * 1000000 / hz;
    return true;
}
