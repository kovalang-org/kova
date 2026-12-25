// Printing, to standard output and standard error (`stdout::print`), apart from the other streams, as a
// system may print and have no standard input and no files.

KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) {
    return stderr_stream ? kova_stream_write(stop, STDERR_FILENO, items, count, KOVA_WRITE_STDERR, at)
                         : kova_stream_write(stop, STDOUT_FILENO, items, count, KOVA_WRITE_STDOUT, at);
}
