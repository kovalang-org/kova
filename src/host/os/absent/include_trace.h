// The files a C compiler looks for can't be observed.

int32_t kovac_host_trace_stop(void *trace) { (void)trace; return -1; }
bool kovac_host_trace_supported(void) { return false; }
void *kovac_host_trace_start(int32_t pid, bool filter_driver) { (void)pid; (void)filter_driver; return 0; }
size_t kovac_host_trace_join(void *trace) { (void)trace; return 0; }
size_t kovac_host_trace_event(const void *trace, size_t at, uint8_t *path, size_t room, int64_t *words, size_t count) {
    (void)trace; (void)at; (void)path; (void)room; (void)words; (void)count;
    return 0;
}
void kovac_host_trace_free(void *trace) { (void)trace; }
