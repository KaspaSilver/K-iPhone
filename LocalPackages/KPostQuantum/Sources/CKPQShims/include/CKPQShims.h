// Plain-bytes calls into K's BoringSSL copy: every key is its 32-byte seed, so nothing in Swift
// touches BoringSSL's structs. Each returns 1 on success, 0 on failure.
#ifndef CKPQ_SHIMS_H
#define CKPQ_SHIMS_H

#include <stddef.h>
#include <stdint.h>

#define KPQ_SEED_BYTES 32
#define KPQ_XWING_PUBLIC_KEY_BYTES 1216
#define KPQ_XWING_CIPHERTEXT_BYTES 1120
#define KPQ_XWING_SHARED_SECRET_BYTES 32
#define KPQ_MLDSA65_PUBLIC_KEY_BYTES 1952
#define KPQ_MLDSA65_SIGNATURE_BYTES 3309

int kpq_xwing_public_key(const uint8_t seed[KPQ_SEED_BYTES], uint8_t out_public_key[KPQ_XWING_PUBLIC_KEY_BYTES]);
int kpq_xwing_encap(const uint8_t public_key[KPQ_XWING_PUBLIC_KEY_BYTES],
                    uint8_t out_ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                    uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]);
// Only for test vectors: the encapsulation's randomness given.
int kpq_xwing_encap_with_entropy(const uint8_t public_key[KPQ_XWING_PUBLIC_KEY_BYTES], const uint8_t eseed[64],
                                 uint8_t out_ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                                 uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]);
int kpq_xwing_decap(const uint8_t seed[KPQ_SEED_BYTES], const uint8_t ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                    uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]);

int kpq_mldsa65_public_key(const uint8_t seed[KPQ_SEED_BYTES], uint8_t out_public_key[KPQ_MLDSA65_PUBLIC_KEY_BYTES]);
int kpq_mldsa65_sign(const uint8_t seed[KPQ_SEED_BYTES], const uint8_t *message, size_t message_len,
                     const uint8_t *context, size_t context_len, uint8_t out_signature[KPQ_MLDSA65_SIGNATURE_BYTES]);
int kpq_mldsa65_verify(const uint8_t public_key[KPQ_MLDSA65_PUBLIC_KEY_BYTES], const uint8_t *signature, size_t signature_len,
                       const uint8_t *message, size_t message_len, const uint8_t *context, size_t context_len);

#endif
