// Faults and stack overflow (`os/sys.h`) on Windows: none is the runtime's yet, so each goes to whoever handles it.

KOVA_SYS void kova_sys_faults_start(void (*handler)(const struct kova_sys_fault *)) {
    (void)handler;
}

KOVA_SYS bool kova_sys_faults_thread(void) {
    return true;
}
