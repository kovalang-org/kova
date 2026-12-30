// A system without signals (`os/sys.h`, "Subjects an OS may lack"): a stop that lists some is never requested.
#define KOVA_ABSENT_SIGNAL 1
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_SYS int kova_real_signals_hold(uint64_t held, const char *at) { return 0; }
KOVA_SYS void kova_real_signals_let_go(uint64_t held) {}
// Windows' part starts these with the program.
__attribute__((unused)) static void kova_signals_start(void) {}

#pragma GCC diagnostic pop
