// A child dies with its parent by the system's own means (`kova_host_hold`): no guard process.

int32_t kova_host_guard(void) {
    return -1;
}

_Noreturn void kova_host_guard_main(int32_t parent, int32_t pipe) {
    (void)parent;
    (void)pipe;
    kova_host_exit(125);
}
