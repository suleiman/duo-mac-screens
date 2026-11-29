// MLCrypto.h — the OpenSSL pieces of GameStream pairing, as a small C API.
//
// Portable (no Apple frameworks) so it can be unit-tested on Linux.
// Every function that hands back a buffer allocates it with malloc; release it
// with mlc_free(). Functions return 0 on success unless noted otherwise.

#ifndef FOLDSIDE_ML_CRYPTO_H
#define FOLDSIDE_ML_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Password of the PKCS#12 blob produced by mlc_generate_identity().
#define MLC_P12_PASSWORD "limelight"

/// Creates the client identity: a 2048-bit RSA key, a self-signed X.509 cert
/// (CN "NVIDIA GameStream Client", 20 years) and a PKCS#12 that iOS can import.
int mlc_generate_identity(char** cert_pem, size_t* cert_pem_len,
                          char** key_pem, size_t* key_pem_len,
                          uint8_t** p12, size_t* p12_len);

/// PEM certificate → DER.
int mlc_pem_to_der(const char* pem, size_t pem_len, uint8_t** der, size_t* der_len);

/// The raw signature bytes of a PEM certificate (used in the pairing hashes).
int mlc_cert_signature(const char* pem, size_t pem_len, uint8_t** sig, size_t* sig_len);

/// RSA/SHA-256 signature of `data` with a PEM private key.
int mlc_sign_sha256(const char* key_pem, size_t key_pem_len, const uint8_t* data, size_t data_len,
                    uint8_t** sig, size_t* sig_len);

/// Returns 1 if `sig` is a valid RSA/SHA-256 signature of `data` by the PEM cert's key, else 0.
int mlc_verify_sha256(const char* cert_pem, size_t cert_pem_len, const uint8_t* data, size_t data_len,
                      const uint8_t* sig, size_t sig_len);

/// AES-128-ECB without padding. `len` must be a multiple of 16. `out` may equal `in`.
int mlc_aes128_ecb(int encrypt, const uint8_t key[16], const uint8_t* in, size_t len, uint8_t* out);

void mlc_sha256(const uint8_t* data, size_t len, uint8_t out[32]);
void mlc_sha1(const uint8_t* data, size_t len, uint8_t out[20]);

/// Cryptographically secure random bytes.
int mlc_random(uint8_t* buf, size_t len);

void mlc_free(void* p);

#ifdef __cplusplus
}
#endif

#endif
