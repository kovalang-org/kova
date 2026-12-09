// Calls the library of this case through digest.h, beside functions of its own under the
// names `std`'s C has inside the library: neither is global there, so the two don't meet.
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "digest.h"

int32_t kova_crypto_sha256(const uint8_t *in, size_t n, uint8_t *out) {
    (void)in;
    (void)out;
    return (int32_t)n;
}

void Hacl_Hash_SHA2_hash_256(uint8_t *output, uint8_t *input, uint32_t input_len) {
    (void)input;
    (void)input_len;
    output[0] = 7;
}

int main(void) {
    uint8_t out[32] = {0};
    digest_sha256((const uint8_t *)"abc", 3, out, sizeof out);
    printf("sha256 of \"abc\": %02x...%02x\n", out[0], out[31]);
    uint8_t mine[1] = {0};
    Hacl_Hash_SHA2_hash_256(mine, NULL, 0);
    printf("the host's own: %d, %d\n", (int)kova_crypto_sha256(NULL, 5, NULL), mine[0]);
    return 0;
}
