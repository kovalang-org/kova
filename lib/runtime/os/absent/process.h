// A system without processes (`os/sys.h`, "Subjects an OS may lack"). No child is ever made, so nothing asks
// of one.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_SYS uint32_t kova_real_process_pid(void) { return 0; }
KOVA_SYS uint8_t kova_real_process_executable(kova_string *out, const char *at) { return 4; }
KOVA_SYS void kova_real_process_start(struct kova_launch *job) { job->child = NULL; job->failure = 4; }
KOVA_SYS uint8_t kova_real_process_output(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, kova_string *out, kova_string *err, const char *at) { return 4; }
KOVA_SYS uint8_t kova_real_child_wait(void *child, const struct kova_stop *stop, uint32_t *code, uint8_t *signal_number, const char *at) { return 4; }
KOVA_SYS uint8_t kova_real_child_signal(void *child, uint8_t number) { return 4; }
KOVA_SYS uint32_t kova_real_child_pid(const void *child) { return 0; }
KOVA_SYS void kova_real_child_detach(void *child, const char *at) {}
KOVA_SYS void kova_real_child_drop(void *child, const char *at) {}
#ifndef KOVA_HAS_PIPES // a system that has them, and no processes yet
KOVA_SYS uint8_t kova_real_process_pipe(int32_t *reader, int32_t *writer) { return 4; }
#endif
KOVA_SYS uint8_t kova_real_process_find(kova_string name, const kova_string *steps, const kova_string *values, size_t step_count, kova_string *out, const char *at) { return KOVA_UNKNOWN_PROGRAM; }

#pragma GCC diagnostic pop
