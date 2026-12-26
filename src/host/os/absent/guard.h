// A child dies with its parent by the system's own means (`kovac_host_hold`): no guard process.

int32_t kovac_host_guard(void) {
    return -1;
}

_Noreturn void kovac_host_guard_main(int32_t parent, int32_t pipe) {
    (void)parent;
    (void)pipe;
    kovac_host_exit(125);
}
