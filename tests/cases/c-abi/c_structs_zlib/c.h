#include <zlib.h>

// `deflateInit` is a macro that passes these two: the size folds to a number.
#define Z_STREAM_SIZE ((int)sizeof(z_stream))
