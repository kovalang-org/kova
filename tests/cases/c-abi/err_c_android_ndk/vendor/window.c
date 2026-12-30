#include <window/size.h>

int32_t window_open(window_size size, const char *title, ...) { return title ? (int32_t)size.width : 0; }
