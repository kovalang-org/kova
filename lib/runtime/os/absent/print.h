// A system that can't print (`os/sys.h`, "Subjects an OS may lack"): another failure, 4.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_RT uint8_t kova_os_print_write(void *stop, bool stderr_stream, const uint8_t *items, size_t count, const char *at) { return 4; }

#pragma GCC diagnostic pop
