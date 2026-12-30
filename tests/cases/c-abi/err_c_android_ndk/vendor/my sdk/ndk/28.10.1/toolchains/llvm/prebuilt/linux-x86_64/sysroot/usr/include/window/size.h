#include <asm/window.h>
#include <stdint.h>
typedef struct { int64_t width; long double scale; } window_size;
int32_t window_open(window_size size, const char *title, ...);
