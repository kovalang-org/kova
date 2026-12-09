// C interface to the vendored HACL*, fiat-crypto, mlkem-native and BearSSL primitives.
// Each function takes `const` inputs borrowed
// for the call and `size_t` lengths, checks what the primitive doesn't before it acts, makes
// one call (a hash or an HMAC: of HACL*'s block functions, as many as its length
// needs), and returns a status: 0; -1 where a length is past what one call takes,
// `UINT32_MAX` bytes, unless it says otherwise; 1 where the primitive refused; none where it
// can't fail. Nothing is kept between calls. A key's length is the caller's to keep: the
// Kova side holds it in its type.
#include <stddef.h>
#include <stdint.h>

// The SHA-256 of the `n` bytes at `in` (FIPS 180-4), its 32 bytes into `out`.
void kova_crypto_sha256(const uint8_t *in, size_t n, uint8_t *out);

// The SHA-384 of the `n` bytes at `in`, its 48 bytes into `out`.
void kova_crypto_sha384(const uint8_t *in, size_t n, uint8_t *out);

// The SHA-512 of the `n` bytes at `in`, its 64 bytes into `out`.
void kova_crypto_sha512(const uint8_t *in, size_t n, uint8_t *out);

// The SHA-1 of the `n` bytes at `in` (RFC 3174), its 20 bytes into `out`.
void kova_crypto_sha1(const uint8_t *in, size_t n, uint8_t *out);

// The MD5 of the `n` bytes at `in` (RFC 1321), its 16 bytes into `out`.
void kova_crypto_md5(const uint8_t *in, size_t n, uint8_t *out);

// Streaming hashes borrow their chaining words, one block of tail and byte count.
// Init sets the chaining words; update returns the new count or UINT64_MAX if it
// would exceed 2^61-1 bytes; digest reads but does not change the state.
void kova_crypto_sha256_init(uint32_t *words);
uint64_t kova_crypto_sha256_update(uint32_t *words, uint8_t *tail, uint64_t total, const uint8_t *in, size_t n);
void kova_crypto_sha256_digest(const uint32_t *words, const uint8_t *tail, uint64_t total, uint8_t *out);

void kova_crypto_sha384_init(uint64_t *words);
uint64_t kova_crypto_sha384_update(uint64_t *words, uint8_t *tail, uint64_t total, const uint8_t *in, size_t n);
void kova_crypto_sha384_digest(const uint64_t *words, const uint8_t *tail, uint64_t total, uint8_t *out);

void kova_crypto_sha512_init(uint64_t *words);
uint64_t kova_crypto_sha512_update(uint64_t *words, uint8_t *tail, uint64_t total, const uint8_t *in, size_t n);
void kova_crypto_sha512_digest(const uint64_t *words, const uint8_t *tail, uint64_t total, uint8_t *out);

void kova_crypto_sha1_init(uint32_t *words);
uint64_t kova_crypto_sha1_update(uint32_t *words, uint8_t *tail, uint64_t total, const uint8_t *in, size_t n);
void kova_crypto_sha1_digest(const uint32_t *words, const uint8_t *tail, uint64_t total, uint8_t *out);

void kova_crypto_md5_init(uint32_t *words);
uint64_t kova_crypto_md5_update(uint32_t *words, uint8_t *tail, uint64_t total, const uint8_t *in, size_t n);
void kova_crypto_md5_digest(const uint32_t *words, const uint8_t *tail, uint64_t total, uint8_t *out);

// The HMAC-SHA-256 of the `n` bytes at `in` under the `key_n` bytes at `key` (RFC 2104),
// its 32 bytes into `out`. HKDF-Extract (RFC 5869, 2.2) is the HMAC of its input under its
// salt.
void kova_crypto_hmac_sha256(const uint8_t *key, size_t key_n, const uint8_t *in, size_t n, uint8_t *out);

// The HMAC-SHA-384, its 48 bytes into `out`, as `kova_crypto_hmac_sha256`.
void kova_crypto_hmac_sha384(const uint8_t *key, size_t key_n, const uint8_t *in, size_t n, uint8_t *out);

// The HMAC-SHA-512, its 64 bytes into `out`, as `kova_crypto_hmac_sha256`.
void kova_crypto_hmac_sha512(const uint8_t *key, size_t key_n, const uint8_t *in, size_t n, uint8_t *out);

// The HMAC-SHA-1 (RFC 2202), its 20 bytes into `out`, as `kova_crypto_hmac_sha256`.
void kova_crypto_hmac_sha1(const uint8_t *key, size_t key_n, const uint8_t *in, size_t n, uint8_t *out);

// HKDF-Expand with SHA-256: `n` bytes into `out` from the `prk_n` bytes at `prk` and the
// `info_n` bytes at `info`; -1 where `n` is past 255 times 32 (RFC 5869, 2.3) or `info_n`
// past 64 KiB: HACL* copies `info` into an array on the stack, which a longer one could
// overflow.
int32_t kova_crypto_hkdf_expand_sha256(const uint8_t *prk, size_t prk_n, const uint8_t *info, size_t info_n, uint8_t *out, size_t n);

// HKDF-Expand with SHA-384; -1 where `n` is past 255 times 48; as
// `kova_crypto_hkdf_expand_sha256`.
int32_t kova_crypto_hkdf_expand_sha384(const uint8_t *prk, size_t prk_n, const uint8_t *info, size_t info_n, uint8_t *out, size_t n);

// HKDF-Expand with SHA-512; -1 where `n` is past 255 times 64; as
// `kova_crypto_hkdf_expand_sha256`.
int32_t kova_crypto_hkdf_expand_sha512(const uint8_t *prk, size_t prk_n, const uint8_t *info, size_t info_n, uint8_t *out, size_t n);

// ChaCha20-Poly1305 (RFC 8439): the `n` bytes at `in` sealed under the 32-byte `key` and
// the 12-byte `nonce`, with the `aad_n` bytes at `aad` authenticated, into the `n` bytes at
// `out`, then the 16 bytes of the tag at `out + n`. `out` has `n + 16` bytes.
int32_t kova_crypto_chacha20poly1305_seal(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// ChaCha20-Poly1305's open: the `n` bytes at `in`, a ciphertext then its 16-byte tag, opened
// into the `n - 16` bytes at `out`; 1 where `n` is under 16 or the tag isn't the one of the
// ciphertext and `aad` under `key` and `nonce`, `out` then left as it was.
int32_t kova_crypto_chacha20poly1305_open(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// 1 where this machine runs AES-GCM. On x86-64 Linux, Vale's assembly runs it, on a CPU with
// AES-NI, PCLMULQDQ, AVX (and the OS saving its registers), SSE2, SSSE3, SSE4.1 and MOVBE, as
// `EverCrypt_AEAD` checks them; else 0, and the functions below give -2. On every other target,
// BearSSL's portable constant-time C runs it, and this is always 1.
int32_t kova_crypto_aes_gcm_available(void);

// The bytes of an AES-128-GCM key expanded, as `kova_crypto_aes128gcm_expand` writes them,
// and of an AES-256-GCM one: Vale's, the round keys (176 and 240 bytes), then GHASH's powers
// of the hash key (128 bytes), as its assembly reads them. BearSSL's context, its round keys,
// takes the first 256 bytes of either.
#define KOVA_CRYPTO_AES128GCM_EXPANDED 304
#define KOVA_CRYPTO_AES256GCM_EXPANDED 368

// AES-128-GCM's 16-byte `key` expanded once for every seal and open under it, into the
// `KOVA_CRYPTO_AES128GCM_EXPANDED` bytes at `out`; -2 where `kova_crypto_aes_gcm_available`
// is 0. The bytes are as secret as the key.
int32_t kova_crypto_aes128gcm_expand(const uint8_t *key, uint8_t *out);

// AES-256-GCM's 32-byte `key` expanded, into `KOVA_CRYPTO_AES256GCM_EXPANDED` bytes, as
// `kova_crypto_aes128gcm_expand`.
int32_t kova_crypto_aes256gcm_expand(const uint8_t *key, uint8_t *out);

// AES-128-GCM (NIST SP 800-38D), a 16-byte tag: the `n` bytes at `in` sealed under the key
// `expanded`, as `kova_crypto_aes128gcm_expand` gives it, and the 12-byte `nonce`, as
// `kova_crypto_chacha20poly1305_seal`; -2 where `kova_crypto_aes_gcm_available` is 0. The
// expanded key is copied, beside Vale's scratch room where Vale runs, to the stack for the
// call, and wiped there after it.
int32_t kova_crypto_aes128gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// AES-128-GCM's open, as `kova_crypto_chacha20poly1305_open`, but where it gives 1 with `n`
// at least 16, `out` holds zeros: Vale decrypts before it compares the tag, and what a forged
// ciphertext decrypts to gives away the keystream at `nonce`, which the glue wipes (the
// portable C compares first, and decrypts nothing); -2 as `kova_crypto_aes128gcm_seal`.
int32_t kova_crypto_aes128gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// AES-256-GCM's seal, under a key `kova_crypto_aes256gcm_expand` expanded, as
// `kova_crypto_aes128gcm_seal`.
int32_t kova_crypto_aes256gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// AES-256-GCM's open, as `kova_crypto_aes128gcm_open`.
int32_t kova_crypto_aes256gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

// X25519 (RFC 7748): the 32-byte public key of the 32-byte private key `private_key`, into
// `out`.
int32_t kova_crypto_x25519_public(const uint8_t *private_key, uint8_t *out);

// X25519: the 32-byte shared secret of `private_key` and the peer's `public_key`, into
// `out`; 1 where it is all zeros (RFC 7748, 6.1: the peer's key is of low order).
int32_t kova_crypto_x25519(const uint8_t *private_key, const uint8_t *public_key, uint8_t *out);

// P-256 ECDH (SP 800-56A): the public key of the 32-byte private key `private_key`, a scalar
// big-endian, into `out`, x then y, 32 bytes each, big-endian; 1 where `private_key` isn't a
// scalar of P-256, 0 or not below the group's order, `out` then a key of no use.
int32_t kova_crypto_p256_public(const uint8_t *private_key, uint8_t *out);

// P-256 ECDH: the 32-byte shared secret of `private_key` and the peer's `point`, x then y as
// `kova_crypto_p256_valid_point` takes it, into `out`: the x of their product (RFC 8446,
// 7.4.2); 1 where `point` isn't a point of P-256 or `private_key` not a scalar of it, `out`
// then bytes of no use. The product's y, which the glue holds for the call, is wiped.
int32_t kova_crypto_p256_ecdh(const uint8_t *private_key, const uint8_t *point, uint8_t *out);

// ML-KEM-768 (FIPS 203), mlkem-native's: the key pair of the 64-byte `seed`, d
// then z (ML-KEM.KeyGen_internal, 6.1), its 1,184-byte encapsulation key into `public_key`,
// its 2,400-byte decapsulation key into `private_key`. mlkem-native wipes the key's
// temporaries on its stack. 1 where it refuses, both keys then zeros: out of memory or a
// failed pairwise test, neither of which this configuration enables.
int32_t kova_crypto_mlkem768_keys(const uint8_t *seed, uint8_t *public_key, uint8_t *private_key);

// ML-KEM-768: the 32-byte shared secret of the decapsulation key `private_key`, 2,400 bytes,
// and the peer's 1,088-byte `ciphertext`, into `out` (ML-KEM.Decaps, 6.3); a ciphertext not
// made for the key gives a secret nobody shares, not an error (implicit rejection). 1 where
// `private_key` fails FIPS 203's check (7.3: its hash of the encapsulation key isn't that
// key's), `out` then untouched.
int32_t kova_crypto_mlkem768_decapsulate(const uint8_t *private_key, const uint8_t *ciphertext, uint8_t *out);

// Signatures, verified: each over public data, so in a time that may depend on it.

// 0 where `point`, x then y, 32 bytes each, big-endian, is a point of P-256: each below p,
// on the curve (SP 800-56A's check); 1 where it isn't.
int32_t kova_crypto_p256_valid_point(const uint8_t *point);

// ECDSA over P-256 (FIPS 186-5): 0 where `r` and `s`, 32 bytes each, big-endian, are a
// signature of a message whose hash's first 32 bytes are at `digest` (FIPS 186-5, 6.4.2:
// a hash longer than the group's order is cut to its bits) under the public key `point`, as
// `kova_crypto_p256_valid_point` takes it; 1 where they aren't, a point off the curve and an
// `r` or `s` of zero or past the group's order too.
int32_t kova_crypto_p256_verify(const uint8_t *point, const uint8_t *digest, const uint8_t *r, const uint8_t *s);

// RSA's public operation, which PKCS#1 v1.5's verification builds on (RFC 8017, 8.2.2):
// `base` to the power `e` modulo `n`, into `out`, each `len` limbs of 64 bits, the least
// significant first, `e` below 2^`e_bits`. 1 where `n` is even or 1, `base` isn't below `n`,
// or `e` is past `e_bits`; -1 where `n` isn't of 2,048 to 8,192 bits (`len` under 32 or
// past 128, its last limb 0, or that limb's top bit 0 at 32 limbs) or `e_bits` is 0 or past
// 64.
int32_t kova_crypto_rsa_power(const uint64_t *n, const uint64_t *base, size_t len, uint64_t e, size_t e_bits, uint64_t *out);

// RSASSA-PSS (RFC 8017, 8.1.2) with SHA-256, MGF1 with SHA-256 too: 0 where the `sig_n`
// bytes at `sig` are a signature of the `msg_n` bytes at `msg` with a salt of `salt` bytes
// under the key whose modulus, of `n_bits` bits, is the `n_n` bytes at `n` and whose
// exponent, of `e_bits` bits, the `e_n` bytes at `e`, each big-endian with no zero byte
// first; 1 where they aren't, or the key isn't one (an even modulus, an exponent of 0).
// -1 where `n_bits` is under 2,048 or past 8,192, `e_bits` 0 or past 64, `n_n` or `e_n`
// isn't the bytes their bits take, or a length is past `UINT32_MAX`.
int32_t kova_crypto_rsa_pss_verify_sha256(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n);

// RSASSA-PSS with SHA-384, as `kova_crypto_rsa_pss_verify_sha256`.
int32_t kova_crypto_rsa_pss_verify_sha384(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n);

// RSASSA-PSS with SHA-512, as `kova_crypto_rsa_pss_verify_sha256`.
int32_t kova_crypto_rsa_pss_verify_sha512(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n);

// P-384's arithmetic, which ECDSA's verification over it (`std::crypto`, Kova) builds on:
// fiat-crypto's verified Montgomery arithmetic (`fiat/`) modulo the field's prime p, and,
// `_scalar_`, modulo the group's order n. A number is six limbs of 64 bits, the least
// significant first, below its modulus: `*_to_montgomery` takes any six limbs and refuses
// those that aren't; the rest take what these functions give, in Montgomery's form, and
// give it (a number past the modulus there makes a wrong result, never a write outside
// `out`). `out` is never an input's limbs.

// `a` into Montgomery's form, into `out`; 1 where `a` isn't below p, `out` then left as it
// was.
int32_t kova_crypto_p384_to_montgomery(const uint64_t *a, uint64_t *out);

// `a` out of Montgomery's form, into `out`.
void kova_crypto_p384_from_montgomery(const uint64_t *a, uint64_t *out);

// `a` times `b` modulo p, into `out`.
void kova_crypto_p384_mul(const uint64_t *a, const uint64_t *b, uint64_t *out);

// `a` squared modulo p, into `out`.
void kova_crypto_p384_square(const uint64_t *a, uint64_t *out);

// `a` plus `b` modulo p, into `out`.
void kova_crypto_p384_add(const uint64_t *a, const uint64_t *b, uint64_t *out);

// `a` minus `b` modulo p, into `out`.
void kova_crypto_p384_sub(const uint64_t *a, const uint64_t *b, uint64_t *out);

// `a` into Montgomery's form modulo n, as `kova_crypto_p384_to_montgomery`; 1 where `a`
// isn't below n.
int32_t kova_crypto_p384_scalar_to_montgomery(const uint64_t *a, uint64_t *out);

// `a` out of Montgomery's form modulo n, into `out`.
void kova_crypto_p384_scalar_from_montgomery(const uint64_t *a, uint64_t *out);

// `a` times `b` modulo n, into `out`.
void kova_crypto_p384_scalar_mul(const uint64_t *a, const uint64_t *b, uint64_t *out);

// `a` squared modulo n, into `out`.
void kova_crypto_p384_scalar_square(const uint64_t *a, uint64_t *out);

// 1 where the `n` bytes at `a` and at `b` are the same, else 0, in a time that depends on
// `n` alone.
int32_t kova_crypto_equal(const uint8_t *a, const uint8_t *b, size_t n);

// Sets the `n` bytes at `p` to zero, a write the C compiler doesn't remove as it would a
// `memset` before a `free`.
void kova_crypto_wipe(uint8_t *p, size_t n);
