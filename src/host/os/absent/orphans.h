// No orphan reaches this process.

bool kovac_host_subreaper(void) {
    return true;
}

int64_t kovac_host_adopted(int32_t leader, int32_t *out, size_t out_len) {
    (void)leader;
    (void)out;
    (void)out_len;
    return 0;
}
