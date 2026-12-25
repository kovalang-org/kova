// Printing, to standard output and standard error (`stdout::print`): the console, which takes everything.

KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) {
    (void)at;
    if (count == 0) return 0;
    // As on every system, a stop keeps back what goes to standard output, never a diagnostic.
    const uint8_t stopped = stderr_stream ? 0 : (uint8_t)kova_stop_reason(stop);
    if (stopped == 0) kova_js_write(stderr_stream ? KOVA_JS_ERROR : KOVA_JS_OUTPUT, items, count);
    return stopped;
}
