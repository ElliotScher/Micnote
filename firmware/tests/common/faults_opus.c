/* Fault wrappers: Opus (faults.h). Generated from the prototypes in
 * the headers below; one per function, each linked with --wrap=<name>.
 * A len or skip fault reports into the call's output length, or its
 * output key ID, or its return value when that is the length. */
#include <opus.h>
#include <stdarg.h>

#include "faults.h"

int __real_opus_encoder_get_size(int channels);
int __wrap_opus_encoder_get_size(int channels);

int __wrap_opus_encoder_get_size(int channels)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("opus_encoder_get_size", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (int)status;
    }
    if (kind == MN_FAULT_SKIP) {
        return (int)len;
    }
    const int got = __real_opus_encoder_get_size(channels);

    return kind == MN_FAULT_LEN ? (int)len : got;
}

int __real_opus_encoder_init(OpusEncoder *st, opus_int32 Fs, int channels, int application);
int __wrap_opus_encoder_init(OpusEncoder *st, opus_int32 Fs, int channels, int application);

int __wrap_opus_encoder_init(OpusEncoder *st, opus_int32 Fs, int channels, int application)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("opus_encoder_init", &status, &len);

    if (kind == MN_FAULT_STATUS || kind == MN_FAULT_SKIP) {
        return (int)status;
    }
    return __real_opus_encoder_init(st, Fs, channels, application);
}

opus_int32 __real_opus_encode(OpusEncoder *st, const opus_int16 *pcm, int frame_size,
                              unsigned char *data, opus_int32 max_data_bytes);
opus_int32 __wrap_opus_encode(OpusEncoder *st, const opus_int16 *pcm, int frame_size,
                              unsigned char *data, opus_int32 max_data_bytes);

opus_int32 __wrap_opus_encode(OpusEncoder *st, const opus_int16 *pcm, int frame_size,
                              unsigned char *data, opus_int32 max_data_bytes)
{
    int status;
    size_t len;
    const enum mn_fault_kind kind = mn_fault_take("opus_encode", &status, &len);

    if (kind == MN_FAULT_STATUS) {
        return (opus_int32)status;
    }
    if (kind == MN_FAULT_SKIP) {
        return (opus_int32)len;
    }
    const opus_int32 got = __real_opus_encode(st, pcm, frame_size, data, max_data_bytes);

    return kind == MN_FAULT_LEN ? (opus_int32)len : got;
}

/* Variadic: every call the firmware makes is an OPUS_SET_* with one
 * opus_int32, which is forwarded. */
int __real_opus_encoder_ctl(OpusEncoder *st, int request, ...);
int __wrap_opus_encoder_ctl(OpusEncoder *st, int request, ...);

int __wrap_opus_encoder_ctl(OpusEncoder *st, int request, ...)
{
    int status;
    size_t len;
    va_list ap;

    va_start(ap, request);
    const opus_int32 value = va_arg(ap, opus_int32);

    va_end(ap);
    if (mn_fault_take("opus_encoder_ctl", &status, &len) != MN_FAULT_NONE) {
        return status;
    }
    return __real_opus_encoder_ctl(st, request, value);
}
