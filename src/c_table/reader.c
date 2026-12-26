// Keep the archive's ABI out of c.h: a kova_ name there prevents development builds
// from reusing code. The compiler sees the same declarations with a private prefix
// (reader.h); the archive still supplies the original two functions.
#include "../host/kova_cread.h"

int kovac_cread(const kova_cread_request *request, kova_cread_buffer *out) {
    return kova_cread(request, out);
}

void kovac_cread_free(kova_cread_buffer *buffer) {
    kova_cread_free(buffer);
}
