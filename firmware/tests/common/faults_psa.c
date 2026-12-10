/* Fault wrappers: PSA Crypto (faults.h). Generated from the prototypes in
 * the headers below; one per function, each linked with --wrap=<name>.
 * A len or skip fault reports into the call's output length, or its
 * output key ID, or its return value when that is the length. */
#include <psa/crypto.h>

#include "faults.h"

psa_status_t __real_psa_import_key(const psa_key_attributes_t *attributes, const uint8_t *data,
                                   size_t data_length, mbedtls_svc_key_id_t *key);
psa_status_t __wrap_psa_import_key(const psa_key_attributes_t *attributes, const uint8_t *data,
                                   size_t data_length, mbedtls_svc_key_id_t *key);

psa_status_t __wrap_psa_import_key(const psa_key_attributes_t *attributes, const uint8_t *data,
                                   size_t data_length, mbedtls_svc_key_id_t *key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_import_key", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *key = (mbedtls_svc_key_id_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_import_key(attributes, data, data_length, key);

    if (kind == MN_FAULT_LEN) {
        *key = (mbedtls_svc_key_id_t)len;
    }
    return got;
}

psa_status_t __real_psa_generate_key(const psa_key_attributes_t *attributes,
                                     mbedtls_svc_key_id_t *key);
psa_status_t __wrap_psa_generate_key(const psa_key_attributes_t *attributes,
                                     mbedtls_svc_key_id_t *key);

psa_status_t __wrap_psa_generate_key(const psa_key_attributes_t *attributes,
                                     mbedtls_svc_key_id_t *key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_generate_key", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *key = (mbedtls_svc_key_id_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_generate_key(attributes, key);

    if (kind == MN_FAULT_LEN) {
        *key = (mbedtls_svc_key_id_t)len;
    }
    return got;
}

psa_status_t __real_psa_export_public_key(mbedtls_svc_key_id_t key, uint8_t *data, size_t data_size,
                                          size_t *data_length);
psa_status_t __wrap_psa_export_public_key(mbedtls_svc_key_id_t key, uint8_t *data, size_t data_size,
                                          size_t *data_length);

psa_status_t __wrap_psa_export_public_key(mbedtls_svc_key_id_t key, uint8_t *data, size_t data_size,
                                          size_t *data_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_export_public_key", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *data_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_export_public_key(key, data, data_size, data_length);

    if (kind == MN_FAULT_LEN) {
        *data_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_raw_key_agreement(psa_algorithm_t alg, mbedtls_svc_key_id_t private_key,
                                          const uint8_t *peer_key, size_t peer_key_length,
                                          uint8_t *output, size_t output_size,
                                          size_t *output_length);
psa_status_t __wrap_psa_raw_key_agreement(psa_algorithm_t alg, mbedtls_svc_key_id_t private_key,
                                          const uint8_t *peer_key, size_t peer_key_length,
                                          uint8_t *output, size_t output_size,
                                          size_t *output_length);

psa_status_t __wrap_psa_raw_key_agreement(psa_algorithm_t alg, mbedtls_svc_key_id_t private_key,
                                          const uint8_t *peer_key, size_t peer_key_length,
                                          uint8_t *output, size_t output_size,
                                          size_t *output_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_raw_key_agreement", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *output_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_raw_key_agreement(
        alg, private_key, peer_key, peer_key_length, output, output_size, output_length);

    if (kind == MN_FAULT_LEN) {
        *output_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_key_derivation_setup(psa_key_derivation_operation_t *operation,
                                             psa_algorithm_t alg);
psa_status_t __wrap_psa_key_derivation_setup(psa_key_derivation_operation_t *operation,
                                             psa_algorithm_t alg);

psa_status_t __wrap_psa_key_derivation_setup(psa_key_derivation_operation_t *operation,
                                             psa_algorithm_t alg)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_key_derivation_setup", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_key_derivation_setup(operation, alg);
}

psa_status_t __real_psa_key_derivation_input_bytes(psa_key_derivation_operation_t *operation,
                                                   psa_key_derivation_step_t step,
                                                   const uint8_t *data, size_t data_length);
psa_status_t __wrap_psa_key_derivation_input_bytes(psa_key_derivation_operation_t *operation,
                                                   psa_key_derivation_step_t step,
                                                   const uint8_t *data, size_t data_length);

psa_status_t __wrap_psa_key_derivation_input_bytes(psa_key_derivation_operation_t *operation,
                                                   psa_key_derivation_step_t step,
                                                   const uint8_t *data, size_t data_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_key_derivation_input_bytes", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_key_derivation_input_bytes(operation, step, data, data_length);
}

psa_status_t __real_psa_key_derivation_input_key(psa_key_derivation_operation_t *operation,
                                                 psa_key_derivation_step_t step,
                                                 mbedtls_svc_key_id_t key);
psa_status_t __wrap_psa_key_derivation_input_key(psa_key_derivation_operation_t *operation,
                                                 psa_key_derivation_step_t step,
                                                 mbedtls_svc_key_id_t key);

psa_status_t __wrap_psa_key_derivation_input_key(psa_key_derivation_operation_t *operation,
                                                 psa_key_derivation_step_t step,
                                                 mbedtls_svc_key_id_t key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_key_derivation_input_key", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_key_derivation_input_key(operation, step, key);
}

psa_status_t __real_psa_key_derivation_output_key(const psa_key_attributes_t *attributes,
                                                  psa_key_derivation_operation_t *operation,
                                                  mbedtls_svc_key_id_t *key);
psa_status_t __wrap_psa_key_derivation_output_key(const psa_key_attributes_t *attributes,
                                                  psa_key_derivation_operation_t *operation,
                                                  mbedtls_svc_key_id_t *key);

psa_status_t __wrap_psa_key_derivation_output_key(const psa_key_attributes_t *attributes,
                                                  psa_key_derivation_operation_t *operation,
                                                  mbedtls_svc_key_id_t *key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_key_derivation_output_key", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *key = (mbedtls_svc_key_id_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_key_derivation_output_key(attributes, operation, key);

    if (kind == MN_FAULT_LEN) {
        *key = (mbedtls_svc_key_id_t)len;
    }
    return got;
}

psa_status_t __real_psa_key_derivation_output_bytes(psa_key_derivation_operation_t *operation,
                                                    uint8_t *output, size_t output_length);
psa_status_t __wrap_psa_key_derivation_output_bytes(psa_key_derivation_operation_t *operation,
                                                    uint8_t *output, size_t output_length);

psa_status_t __wrap_psa_key_derivation_output_bytes(psa_key_derivation_operation_t *operation,
                                                    uint8_t *output, size_t output_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_key_derivation_output_bytes", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_key_derivation_output_bytes(operation, output, output_length);
}

psa_status_t __real_psa_aead_encrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *plaintext, size_t plaintext_length,
                                     uint8_t *ciphertext, size_t ciphertext_size,
                                     size_t *ciphertext_length);
psa_status_t __wrap_psa_aead_encrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *plaintext, size_t plaintext_length,
                                     uint8_t *ciphertext, size_t ciphertext_size,
                                     size_t *ciphertext_length);

psa_status_t __wrap_psa_aead_encrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *plaintext, size_t plaintext_length,
                                     uint8_t *ciphertext, size_t ciphertext_size,
                                     size_t *ciphertext_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_aead_encrypt", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *ciphertext_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_aead_encrypt(
        key, alg, nonce, nonce_length, additional_data, additional_data_length, plaintext,
        plaintext_length, ciphertext, ciphertext_size, ciphertext_length);

    if (kind == MN_FAULT_LEN) {
        *ciphertext_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_aead_decrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *ciphertext, size_t ciphertext_length,
                                     uint8_t *plaintext, size_t plaintext_size,
                                     size_t *plaintext_length);
psa_status_t __wrap_psa_aead_decrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *ciphertext, size_t ciphertext_length,
                                     uint8_t *plaintext, size_t plaintext_size,
                                     size_t *plaintext_length);

psa_status_t __wrap_psa_aead_decrypt(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                     const uint8_t *nonce, size_t nonce_length,
                                     const uint8_t *additional_data, size_t additional_data_length,
                                     const uint8_t *ciphertext, size_t ciphertext_length,
                                     uint8_t *plaintext, size_t plaintext_size,
                                     size_t *plaintext_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_aead_decrypt", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *plaintext_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_aead_decrypt(
        key, alg, nonce, nonce_length, additional_data, additional_data_length, ciphertext,
        ciphertext_length, plaintext, plaintext_size, plaintext_length);

    if (kind == MN_FAULT_LEN) {
        *plaintext_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_hash_compute(psa_algorithm_t alg, const uint8_t *input, size_t input_length,
                                     uint8_t *hash, size_t hash_size, size_t *hash_length);
psa_status_t __wrap_psa_hash_compute(psa_algorithm_t alg, const uint8_t *input, size_t input_length,
                                     uint8_t *hash, size_t hash_size, size_t *hash_length);

psa_status_t __wrap_psa_hash_compute(psa_algorithm_t alg, const uint8_t *input, size_t input_length,
                                     uint8_t *hash, size_t hash_size, size_t *hash_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_hash_compute", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *hash_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got =
        __real_psa_hash_compute(alg, input, input_length, hash, hash_size, hash_length);

    if (kind == MN_FAULT_LEN) {
        *hash_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_hash_setup(psa_hash_operation_t *operation, psa_algorithm_t alg);
psa_status_t __wrap_psa_hash_setup(psa_hash_operation_t *operation, psa_algorithm_t alg);

psa_status_t __wrap_psa_hash_setup(psa_hash_operation_t *operation, psa_algorithm_t alg)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_hash_setup", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_hash_setup(operation, alg);
}

psa_status_t __real_psa_hash_update(psa_hash_operation_t *operation, const uint8_t *input,
                                    size_t input_length);
psa_status_t __wrap_psa_hash_update(psa_hash_operation_t *operation, const uint8_t *input,
                                    size_t input_length);

psa_status_t __wrap_psa_hash_update(psa_hash_operation_t *operation, const uint8_t *input,
                                    size_t input_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_hash_update", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_hash_update(operation, input, input_length);
}

psa_status_t __real_psa_hash_finish(psa_hash_operation_t *operation, uint8_t *hash,
                                    size_t hash_size, size_t *hash_length);
psa_status_t __wrap_psa_hash_finish(psa_hash_operation_t *operation, uint8_t *hash,
                                    size_t hash_size, size_t *hash_length);

psa_status_t __wrap_psa_hash_finish(psa_hash_operation_t *operation, uint8_t *hash,
                                    size_t hash_size, size_t *hash_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_hash_finish", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *hash_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_hash_finish(operation, hash, hash_size, hash_length);

    if (kind == MN_FAULT_LEN) {
        *hash_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_generate_random(uint8_t *output, size_t output_size);
psa_status_t __wrap_psa_generate_random(uint8_t *output, size_t output_size);

psa_status_t __wrap_psa_generate_random(uint8_t *output, size_t output_size)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_generate_random", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_generate_random(output, output_size);
}

psa_status_t __real_psa_destroy_key(mbedtls_svc_key_id_t key);
psa_status_t __wrap_psa_destroy_key(mbedtls_svc_key_id_t key);

psa_status_t __wrap_psa_destroy_key(mbedtls_svc_key_id_t key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_destroy_key", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_destroy_key(key);
}

psa_status_t __real_psa_get_key_attributes(mbedtls_svc_key_id_t key,
                                           psa_key_attributes_t *attributes);
psa_status_t __wrap_psa_get_key_attributes(mbedtls_svc_key_id_t key,
                                           psa_key_attributes_t *attributes);

psa_status_t __wrap_psa_get_key_attributes(mbedtls_svc_key_id_t key,
                                           psa_key_attributes_t *attributes)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_get_key_attributes", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_get_key_attributes(key, attributes);
}

psa_status_t __real_psa_copy_key(mbedtls_svc_key_id_t source_key,
                                 const psa_key_attributes_t *attributes,
                                 mbedtls_svc_key_id_t *target_key);
psa_status_t __wrap_psa_copy_key(mbedtls_svc_key_id_t source_key,
                                 const psa_key_attributes_t *attributes,
                                 mbedtls_svc_key_id_t *target_key);

psa_status_t __wrap_psa_copy_key(mbedtls_svc_key_id_t source_key,
                                 const psa_key_attributes_t *attributes,
                                 mbedtls_svc_key_id_t *target_key)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_copy_key", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *target_key = (mbedtls_svc_key_id_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_copy_key(source_key, attributes, target_key);

    if (kind == MN_FAULT_LEN) {
        *target_key = (mbedtls_svc_key_id_t)len;
    }
    return got;
}

psa_status_t __real_psa_mac_compute(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                    const uint8_t *input, size_t input_length, uint8_t *mac,
                                    size_t mac_size, size_t *mac_length);
psa_status_t __wrap_psa_mac_compute(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                    const uint8_t *input, size_t input_length, uint8_t *mac,
                                    size_t mac_size, size_t *mac_length);

psa_status_t __wrap_psa_mac_compute(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                    const uint8_t *input, size_t input_length, uint8_t *mac,
                                    size_t mac_size, size_t *mac_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_mac_compute", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *mac_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got =
        __real_psa_mac_compute(key, alg, input, input_length, mac, mac_size, mac_length);

    if (kind == MN_FAULT_LEN) {
        *mac_length = (size_t)len;
    }
    return got;
}

psa_status_t __real_psa_mac_verify(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                   const uint8_t *input, size_t input_length, const uint8_t *mac,
                                   size_t mac_length);
psa_status_t __wrap_psa_mac_verify(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                   const uint8_t *input, size_t input_length, const uint8_t *mac,
                                   size_t mac_length);

psa_status_t __wrap_psa_mac_verify(mbedtls_svc_key_id_t key, psa_algorithm_t alg,
                                   const uint8_t *input, size_t input_length, const uint8_t *mac,
                                   size_t mac_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_mac_verify", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_mac_verify(key, alg, input, input_length, mac, mac_length);
}

psa_status_t __real_psa_mac_sign_setup(psa_mac_operation_t *operation, mbedtls_svc_key_id_t key,
                                       psa_algorithm_t alg);
psa_status_t __wrap_psa_mac_sign_setup(psa_mac_operation_t *operation, mbedtls_svc_key_id_t key,
                                       psa_algorithm_t alg);

psa_status_t __wrap_psa_mac_sign_setup(psa_mac_operation_t *operation, mbedtls_svc_key_id_t key,
                                       psa_algorithm_t alg)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_mac_sign_setup", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_mac_sign_setup(operation, key, alg);
}

psa_status_t __real_psa_mac_update(psa_mac_operation_t *operation, const uint8_t *input,
                                   size_t input_length);
psa_status_t __wrap_psa_mac_update(psa_mac_operation_t *operation, const uint8_t *input,
                                   size_t input_length);

psa_status_t __wrap_psa_mac_update(psa_mac_operation_t *operation, const uint8_t *input,
                                   size_t input_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_mac_update", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (psa_status_t)status;
    }
    return __real_psa_mac_update(operation, input, input_length);
}

psa_status_t __real_psa_mac_sign_finish(psa_mac_operation_t *operation, uint8_t *mac,
                                        size_t mac_size, size_t *mac_length);
psa_status_t __wrap_psa_mac_sign_finish(psa_mac_operation_t *operation, uint8_t *mac,
                                        size_t mac_size, size_t *mac_length);

psa_status_t __wrap_psa_mac_sign_finish(psa_mac_operation_t *operation, uint8_t *mac,
                                        size_t mac_size, size_t *mac_length)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("psa_mac_sign_finish", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (psa_status_t)status;
    }
    if (kind == MN_FAULT_SKIP) {
        *mac_length = (size_t)len;
        return (psa_status_t)status;
    }
    const psa_status_t got = __real_psa_mac_sign_finish(operation, mac, mac_size, mac_length);

    if (kind == MN_FAULT_LEN) {
        *mac_length = (size_t)len;
    }
    return got;
}
