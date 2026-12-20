#include "CKPQShims.h"

#include <stdlib.h>
#include <CKPQBoringSSL_bytestring.h>
#include <CKPQBoringSSL_mem.h>
#include <CKPQBoringSSL_mldsa.h>
#include <CKPQBoringSSL_xwing.h>

static struct XWING_private_key *xwing_key(const uint8_t seed[KPQ_SEED_BYTES]) {
    struct XWING_private_key *key = malloc(sizeof(struct XWING_private_key));
    if (key == NULL) return NULL;
    CBS cbs;
    CBS_init(&cbs, seed, KPQ_SEED_BYTES);
    if (!XWING_parse_private_key(key, &cbs)) {
        OPENSSL_cleanse(key, sizeof(*key));
        free(key);
        return NULL;
    }
    return key;
}

static void drop_xwing(struct XWING_private_key *key) {
    OPENSSL_cleanse(key, sizeof(*key));
    free(key);
}

int kpq_xwing_public_key(const uint8_t seed[KPQ_SEED_BYTES], uint8_t out_public_key[KPQ_XWING_PUBLIC_KEY_BYTES]) {
    struct XWING_private_key *key = xwing_key(seed);
    if (key == NULL) return 0;
    int ok = XWING_public_from_private(out_public_key, key);
    drop_xwing(key);
    return ok;
}

int kpq_xwing_encap(const uint8_t public_key[KPQ_XWING_PUBLIC_KEY_BYTES],
                    uint8_t out_ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                    uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]) {
    return XWING_encap(out_ciphertext, out_shared_secret, public_key);
}

int kpq_xwing_encap_with_entropy(const uint8_t public_key[KPQ_XWING_PUBLIC_KEY_BYTES], const uint8_t eseed[64],
                                 uint8_t out_ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                                 uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]) {
    return XWING_encap_external_entropy(out_ciphertext, out_shared_secret, public_key, eseed);
}

int kpq_xwing_decap(const uint8_t seed[KPQ_SEED_BYTES], const uint8_t ciphertext[KPQ_XWING_CIPHERTEXT_BYTES],
                    uint8_t out_shared_secret[KPQ_XWING_SHARED_SECRET_BYTES]) {
    struct XWING_private_key *key = xwing_key(seed);
    if (key == NULL) return 0;
    int ok = XWING_decap(out_shared_secret, ciphertext, key);
    drop_xwing(key);
    return ok;
}

static struct MLDSA65_private_key *mldsa_key(const uint8_t seed[KPQ_SEED_BYTES]) {
    struct MLDSA65_private_key *key = malloc(sizeof(struct MLDSA65_private_key));
    if (key == NULL) return NULL;
    if (!MLDSA65_private_key_from_seed(key, seed, KPQ_SEED_BYTES)) {
        OPENSSL_cleanse(key, sizeof(*key));
        free(key);
        return NULL;
    }
    return key;
}

static void drop_mldsa(struct MLDSA65_private_key *key) {
    OPENSSL_cleanse(key, sizeof(*key));
    free(key);
}

int kpq_mldsa65_public_key(const uint8_t seed[KPQ_SEED_BYTES], uint8_t out_public_key[KPQ_MLDSA65_PUBLIC_KEY_BYTES]) {
    struct MLDSA65_private_key *key = mldsa_key(seed);
    if (key == NULL) return 0;
    struct MLDSA65_public_key *pub = malloc(sizeof(struct MLDSA65_public_key));
    int ok = 0;
    if (pub != NULL && MLDSA65_public_from_private(pub, key)) {
        CBB cbb;
        if (CBB_init_fixed(&cbb, out_public_key, KPQ_MLDSA65_PUBLIC_KEY_BYTES)
            && MLDSA65_marshal_public_key(&cbb, pub)
            && CBB_len(&cbb) == KPQ_MLDSA65_PUBLIC_KEY_BYTES) {
            ok = 1;
        }
        CBB_cleanup(&cbb);
    }
    free(pub);
    drop_mldsa(key);
    return ok;
}

int kpq_mldsa65_sign(const uint8_t seed[KPQ_SEED_BYTES], const uint8_t *message, size_t message_len,
                     const uint8_t *context, size_t context_len, uint8_t out_signature[KPQ_MLDSA65_SIGNATURE_BYTES]) {
    struct MLDSA65_private_key *key = mldsa_key(seed);
    if (key == NULL) return 0;
    int ok = MLDSA65_sign(out_signature, key, message, message_len, context, context_len);
    drop_mldsa(key);
    return ok;
}

int kpq_mldsa65_verify(const uint8_t public_key[KPQ_MLDSA65_PUBLIC_KEY_BYTES], const uint8_t *signature, size_t signature_len,
                       const uint8_t *message, size_t message_len, const uint8_t *context, size_t context_len) {
    struct MLDSA65_public_key *pub = malloc(sizeof(struct MLDSA65_public_key));
    if (pub == NULL) return 0;
    CBS cbs;
    CBS_init(&cbs, public_key, KPQ_MLDSA65_PUBLIC_KEY_BYTES);
    int ok = MLDSA65_parse_public_key(pub, &cbs)
        && MLDSA65_verify(pub, signature, signature_len, message, message_len, context, context_len);
    free(pub);
    return ok;
}
