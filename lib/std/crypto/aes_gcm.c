#include "c.h"
#include <string.h>
#include "hacl/EverCrypt_AEAD.h"
#include "hacl/internal/EverCrypt_AEAD.h"
#include "hacl/internal/Vale.h"
#include "hacl/lib_memzero0.h"

#include "cpu.h"

// AES-GCM: Vale's verified assembly where `hacl/config.h` builds it, x86-64 Linux and
// Windows, on a CPU with its instructions; else BearSSL's portable constant-time C, at the
// end of this file: on every other target, and on an x86-64 CPU without them, as a VM's
// default CPU type often is. The two expand a key to different bytes, so which one runs is decided once a
// process, by `kova__crypto_aes_gcm_cpu`, and every expand, seal and open asks it: a key is always read
// by the code that expanded it.
static void portable_aes_gcm_expand(const uint8_t *key, size_t key_n, uint8_t *out);
static int32_t portable_aes_gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);
static int32_t portable_aes_gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

#if HACL_CAN_COMPILE_VALE
// EverCrypt's status, as `c.h` gives it: `AuthenticationFailure` where a tag differs; its
// `UnsupportedAlgorithm`, where the CPU lacks an instruction, `kova__crypto_aes_gcm_cpu` rules out.
static int32_t aes_gcm_status(EverCrypt_Error_error_code e) {
    if (e == EverCrypt_Error_Success) return 0;
    if (e == EverCrypt_Error_AuthenticationFailure) return 1;
    return -2;
}

// Vale's key expansion, as `EverCrypt_AEAD_create_in` makes it, but into Kova's bytes
// rather than a `malloc`'d state: the round keys, then GHASH's powers of the hash key.
void kova_crypto_aes128gcm_expand(const uint8_t *key, uint8_t *out) {
    if (!kova__crypto_aes_gcm_cpu()) {
        portable_aes_gcm_expand(key, 16, out);
        return;
    }
    aes128_key_expansion((uint8_t *)key, out);
    aes128_keyhash_init(out, out + 176);
}

void kova_crypto_aes256gcm_expand(const uint8_t *key, uint8_t *out) {
    if (!kova__crypto_aes_gcm_cpu()) {
        portable_aes_gcm_expand(key, 32, out);
        return;
    }
    aes256_key_expansion((uint8_t *)key, out);
    aes256_keyhash_init(out, out + 240);
}

// EverCrypt's state of an expanded key, on the stack: the key, then the scratch room Vale
// writes after it (`EverCrypt_AEAD_create_in`'s 480 and 544 bytes), which is why the
// expanded key is copied rather than borrowed. Wiped after the call, scratch and key alike.
#define AES128_STATE 480
#define AES256_STATE 544

int32_t kova_crypto_aes128gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    if (!kova__crypto_aes_gcm_cpu()) return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
    uint8_t ek[AES128_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES128GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES128, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_encrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, (uint32_t)n, out, out + n);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes128gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || (uint64_t)n > UINT64_C(16) + UINT32_MAX) return -1;
    if (n < 16) return 1;
    if (!kova__crypto_aes_gcm_cpu()) return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
    uint32_t len = (uint32_t)(n - 16);
    uint8_t ek[AES128_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES128GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES128, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_decrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, len, (uint8_t *)in + len, out);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    if (e == EverCrypt_Error_AuthenticationFailure) Lib_Memzero0_memzero0(out, len);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes256gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    if (!kova__crypto_aes_gcm_cpu()) return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
    uint8_t ek[AES256_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES256GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES256, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_encrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, (uint32_t)n, out, out + n);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes256gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || (uint64_t)n > UINT64_C(16) + UINT32_MAX) return -1;
    if (n < 16) return 1;
    if (!kova__crypto_aes_gcm_cpu()) return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
    uint32_t len = (uint32_t)(n - 16);
    uint8_t ek[AES256_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES256GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES256, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_decrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, len, (uint8_t *)in + len, out);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    if (e == EverCrypt_Error_AuthenticationFailure) Lib_Memzero0_memzero0(out, len);
    return aes_gcm_status(e);
}
#endif

// AES-GCM where Vale doesn't run it: BearSSL's constant-time C, which neither looks up a table
// by a secret nor branches on one: AES bitsliced over 64-bit words (`aes_ct64`) in counter mode,
// and GHASH by integer multiplications whose carries can't reach the bits kept
// (`ghash_ctmul64`). GCM over the two is here (NIST SP 800-38D, a 96-bit nonce), each called
// directly: BearSSL's own GCM calls the cipher through a table of functions cast to another
// type, which `--sanitize` stops at. Its functions are global, renamed by `crypto_names.h` as
// HACL*'s are. Last in the file: `inner.h`'s macros (`MUL`, `GE`, …) reach no code after it.
// Bytes are read and written one at a time on every target: on x86, `inner.h` would read a
// word through a pointer that may not be aligned (a key or nonce at any address), undefined
// behaviour that `--sanitize` stops at.
#define BR_LE_UNALIGNED 0
#define BR_BE_UNALIGNED 0
#include "bearssl/aes_ct64.c"
#include "bearssl/aes_ct64_enc.c"
#include "bearssl/aes_ct64_ctr.c"
#include "bearssl/ghash_ctmul64.c"
#include "bearssl/dec32le.c"
#include "bearssl/enc32le.c"

// The expanded key is aes_ct64's context in counter mode, as `br_aes_ct64_ctr_init` writes
// it, copied whole: its fields are BearSSL's to read, not ours.
_Static_assert(sizeof(br_aes_ct64_ctr_keys) <= KOVA_CRYPTO_AES128GCM_EXPANDED, "aes_ct64's context fits an expanded AES-128-GCM key");

static void portable_aes_gcm_expand(const uint8_t *key, size_t key_n, uint8_t *out) {
    br_aes_ct64_ctr_keys keys;
    br_aes_ct64_ctr_init(&keys, key, key_n);
    memcpy(out, &keys, sizeof keys);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
}

// GCM's tag of `aad` and the ciphertext `c`, `c_n` bytes, under the context `keys` and
// `nonce`, into `tag`: GHASH under the hash key, the encrypted zero block (counter 0 of a
// zero nonce), of each, zero-padded, then of their lengths in bits, XORed with the first
// counter block's keystream (counter 1). The hash key and GHASH's state are wiped after.
static void aes_gcm_tag(const br_aes_ct64_ctr_keys *keys, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *c, size_t c_n, uint8_t *tag) {
    uint8_t h[16] = {0};
    uint8_t zero_nonce[12] = {0};
    br_aes_ct64_ctr_run(keys, zero_nonce, 0, h, sizeof h);
    uint8_t y[16] = {0};
    uint8_t lengths[16];
    br_enc64be(lengths, (uint64_t)aad_n << 3);
    br_enc64be(lengths + 8, (uint64_t)c_n << 3);
    br_ghash_ctmul64(y, h, aad, aad_n);
    br_ghash_ctmul64(y, h, c, c_n);
    br_ghash_ctmul64(y, h, lengths, sizeof lengths);
    memset(tag, 0, 16);
    br_aes_ct64_ctr_run(keys, nonce, 1, tag, 16);
    for (size_t i = 0; i < 16; i++) tag[i] ^= y[i];
    Lib_Memzero0_memzero0(h, sizeof h);
    Lib_Memzero0_memzero0(y, sizeof y);
}

// The context is copied from `expanded` to the stack for the call and wiped there after; the
// stack frames of BearSSL's own functions are not wiped. The message is encrypted in place in
// `out`, from counter 2.
static int32_t portable_aes_gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    br_aes_ct64_ctr_keys keys;
    memcpy(&keys, expanded, sizeof keys);
    if (n > 0) memcpy(out, in, n);
    br_aes_ct64_ctr_run(&keys, nonce, 2, out, n);
    aes_gcm_tag(&keys, nonce, aad, aad_n, out, n, out + n);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
    return 0;
}

// The tag is checked, in constant time, before anything is decrypted: where it differs,
// `out` is only zeroed, as on Vale's path.
static int32_t portable_aes_gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || (uint64_t)n > UINT64_C(16) + UINT32_MAX) return -1;
    if (n < 16) return 1;
    size_t len = n - 16;
    br_aes_ct64_ctr_keys keys;
    memcpy(&keys, expanded, sizeof keys);
    uint8_t tag[16];
    aes_gcm_tag(&keys, nonce, aad, aad_n, in, len, tag);
    int32_t ok = kova_crypto_equal(tag, in + len, sizeof tag);
    if (ok) {
        if (len > 0) memcpy(out, in, len);
        br_aes_ct64_ctr_run(&keys, nonce, 2, out, len);
    } else {
        Lib_Memzero0_memzero0(out, len);
    }
    Lib_Memzero0_memzero0(tag, sizeof tag);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
    return ok ? 0 : 1;
}

// Where `hacl/config.h` builds no assembly, the portable C alone.
#if !HACL_CAN_COMPILE_VALE
void kova_crypto_aes128gcm_expand(const uint8_t *key, uint8_t *out) {
    portable_aes_gcm_expand(key, 16, out);
}

void kova_crypto_aes256gcm_expand(const uint8_t *key, uint8_t *out) {
    portable_aes_gcm_expand(key, 32, out);
}

int32_t kova_crypto_aes128gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes128gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes256gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes256gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
}
#endif
