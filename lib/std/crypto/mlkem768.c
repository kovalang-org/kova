#include "c.h"

// The portable ML-KEM-768 build exposes deterministic key generation and decapsulation.
// The caller supplies the seed. Implementation functions are `static` except for SHA-3 and
// Keccak symbols, which take the module's own prefix, `kova__crypto_`, as the names
// `crypto_names.h` renames do.
#define MLK_CONFIG_FILE "mlkem/mlkem_native_config.h"
#define MLK_CONFIG_PARAMETER_SET 768
#define MLK_CONFIG_NAMESPACE_PREFIX kova__crypto_mlkem
#define MLK_CONFIG_NO_RANDOMIZED_API
#define MLK_CONFIG_NO_ENCAPS_API
#define MLK_CONFIG_INTERNAL_API_QUALIFIER static
#define MLK_CONFIG_EXTERNAL_API_QUALIFIER static
#include "mlkem/mlkem_native.c"

int32_t kova_crypto_mlkem768_keys(const uint8_t *seed, uint8_t *public_key, uint8_t *private_key) {
    return kova__crypto_mlkem_keypair_derand(public_key, private_key, seed) == 0 ? 0 : 1;
}

int32_t kova_crypto_mlkem768_decapsulate(const uint8_t *private_key, const uint8_t *ciphertext, uint8_t *out) {
    return kova__crypto_mlkem_dec(out, ciphertext, private_key) == 0 ? 0 : 1;
}
