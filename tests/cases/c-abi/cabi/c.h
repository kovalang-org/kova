// c.h, beside the manifest: the C this package calls. Ordinary C.
#include <zlib.h>

// deflateInit is a macro that passes ZLIB_VERSION and sizeof(z_stream), so it gets a typed function.
// c::cabi_deflate_init(ptr::of(mut d.strm), level) calls it: zlib keeps the address.
static inline int cabi_deflate_init(z_stream *strm, int level) {
    return deflateInit(strm, level);
}

