#pragma GCC system_header
#pragma GCC diagnostic ignored "-Wdate-time"
#define PASTE(a, b) a ## b
static const char *now(void) { return PASTE(__TI, ME__); }
