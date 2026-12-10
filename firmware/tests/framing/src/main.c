/*
 * Link framing: round trips, frames split and merged across transport
 * packets, and every way a hostile byte stream is rejected. Mirrors
 * core/tests/framing_test.cpp.
 *
 * Frames and framers are static: each is over 4 KB, more than a ztest
 * thread's stack.
 */
#include <errno.h>
#include <string.h>

#include <zephyr/ztest.h>

#include "framing.h"

static struct mn_framer framer;
static micnote_v1_Frame frame;
static micnote_v1_Frame sent;
static uint8_t wire[3 * MN_FRAME_MAX_WIRE];

static void before_each(void *fixture)
{
    ARG_UNUSED(fixture);
    mn_framer_init(&framer);
    memset(&frame, 0, sizeof(frame));
    memset(&sent, 0, sizeof(sent));
}

ZTEST_SUITE(framing, NULL, NULL, before_each, NULL, NULL);

static void set_time_frame(micnote_v1_Frame *f, uint32_t req_id, uint64_t unix_ms)
{
    memset(f, 0, sizeof(*f));
    f->req_id = req_id;
    f->which_body = micnote_v1_Frame_set_time_tag;
    f->body.set_time.unix_ms = unix_ms;
    f->body.set_time.tz_offset_min = -300;
}

/* The largest message: a Chunk with a full payload. */
static void full_chunk_frame(micnote_v1_Frame *f)
{
    memset(f, 0, sizeof(*f));
    f->req_id = UINT32_MAX;
    f->which_body = micnote_v1_Frame_chunk_tag;
    f->body.chunk.recording_id = UINT64_MAX;
    f->body.chunk.seq = UINT32_MAX;
    f->body.chunk.payload.size = sizeof(f->body.chunk.payload.bytes);
    for (size_t i = 0; i < f->body.chunk.payload.size; i++) {
        f->body.chunk.payload.bytes[i] = (uint8_t)i;
    }
}

static size_t encode(const micnote_v1_Frame *f, uint8_t *buf, size_t cap)
{
    const int n = mn_frame_encode(f, buf, cap);

    zassert_true(n > 0, "encode failed: %d", n);
    return (size_t)n;
}

static void assert_set_time(const micnote_v1_Frame *f, uint32_t req_id, uint64_t unix_ms)
{
    zassert_equal(f->req_id, req_id);
    zassert_equal(f->which_body, micnote_v1_Frame_set_time_tag);
    zassert_equal(f->body.set_time.unix_ms, unix_ms);
    zassert_equal(f->body.set_time.tz_offset_min, -300);
}

ZTEST(framing, test_round_trip)
{
    set_time_frame(&sent, 7, 1763700000000ULL);
    const size_t n = encode(&sent, wire, sizeof(wire));

    zassert_equal(mn_framer_push(&framer, wire, n), n);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    assert_set_time(&frame, 7, 1763700000000ULL);
    zassert_equal(framer.len, 0);
}

ZTEST(framing, test_largest_frame_has_two_byte_prefix)
{
    full_chunk_frame(&sent);
    const size_t n = encode(&sent, wire, sizeof(wire));

    /* MN_FRAME_MAX_WIRE leaves room for a sealed frame's tag. */
    zassert_equal(n, MN_FRAME_MAX_WIRE - MN_FRAME_TAG_SIZE);
    zassert_equal(mn_framer_push(&framer, wire, n), n);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    zassert_equal(frame.req_id, UINT32_MAX);
    zassert_equal(frame.which_body, micnote_v1_Frame_chunk_tag);
    zassert_equal(frame.body.chunk.recording_id, UINT64_MAX);
    zassert_equal(frame.body.chunk.seq, UINT32_MAX);
    zassert_equal(frame.body.chunk.payload.size, sent.body.chunk.payload.size);
    zassert_mem_equal(frame.body.chunk.payload.bytes, sent.body.chunk.payload.bytes,
                      sent.body.chunk.payload.size);
}

/* A zero-length frame is an empty Frame; rejecting it is the dispatcher's
 * job (Error{BAD_REQUEST}), not the framing's. */
ZTEST(framing, test_empty_frame_is_valid)
{
    const uint8_t bytes[] = {0x00};

    mn_framer_push(&framer, bytes, sizeof(bytes));
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    zassert_equal(frame.which_body, 0);
}

ZTEST(framing, test_byte_at_a_time)
{
    full_chunk_frame(&sent);
    const size_t n = encode(&sent, wire, sizeof(wire));

    for (size_t i = 0; i + 1 < n; i++) {
        zassert_equal(mn_framer_push(&framer, &wire[i], 1), 1);
        zassert_equal(mn_framer_next(&framer, &frame), 0, "completed early at byte %zu", i);
    }
    mn_framer_push(&framer, &wire[n - 1], 1);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
}

ZTEST(framing, test_several_frames_in_one_push)
{
    size_t n = 0;

    for (uint32_t id = 1; id <= 3; id++) {
        set_time_frame(&sent, id, id * 1000ULL);
        n += encode(&sent, &wire[n], sizeof(wire) - n);
    }
    /* Half of a fourth frame, which must stay buffered. */
    uint8_t fourth[MN_FRAME_MAX_WIRE];

    set_time_frame(&sent, 4, 4000);
    const size_t fourth_len = encode(&sent, fourth, sizeof(fourth));

    memcpy(&wire[n], fourth, 3);
    n += 3;

    mn_framer_push(&framer, wire, n);
    for (uint32_t id = 1; id <= 3; id++) {
        zassert_equal(mn_framer_next(&framer, &frame), 1);
        assert_set_time(&frame, id, id * 1000ULL);
    }
    zassert_equal(mn_framer_next(&framer, &frame), 0);
    zassert_equal(framer.len, 3);

    mn_framer_push(&framer, &fourth[3], fourth_len - 3);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    assert_set_time(&frame, 4, 4000);
}

ZTEST(framing, test_needs_more_bytes)
{
    zassert_equal(mn_framer_next(&framer, &frame), 0);

    const uint8_t half_prefix[] = {0x80};

    mn_framer_push(&framer, half_prefix, sizeof(half_prefix));
    zassert_equal(mn_framer_next(&framer, &frame), 0);
}

/* Firmware only: the buffer is fixed, so a push past one largest frame takes
 * what fits, and the caller pushes the rest after draining. */
ZTEST(framing, test_push_stops_when_full)
{
    full_chunk_frame(&sent);
    const size_t one = encode(&sent, wire, sizeof(wire));
    const size_t two = one + encode(&sent, &wire[one], sizeof(wire) - one);

    const size_t took = mn_framer_push(&framer, wire, two);

    zassert_equal(took, MN_FRAME_MAX_WIRE);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    zassert_equal(mn_framer_push(&framer, &wire[took], two - took), two - took);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    zassert_equal(framer.len, 0);
}

ZTEST(framing, test_rejects_overlong_prefix)
{
    /* A 3-byte varint, even one whose value would be small. */
    const uint8_t bytes[] = {0x80, 0x80, 0x00};

    mn_framer_push(&framer, bytes, sizeof(bytes));
    zassert_equal(mn_framer_next(&framer, &frame), -EPROTO);
}

ZTEST(framing, test_rejects_oversized_length)
{
    /* 0xFF 0x7F = 16383, past micnote_v1_Frame_size but within two bytes. */
    const uint8_t bytes[] = {0xFF, 0x7F};

    mn_framer_push(&framer, bytes, sizeof(bytes));
    zassert_equal(mn_framer_next(&framer, &frame), -EMSGSIZE);
    zassert_equal(framer.len, 0);
}

ZTEST(framing, test_rejects_garbage_body)
{
    /* Length 2: field 1 (req_id) as a varint, cut off mid-varint. */
    const uint8_t bytes[] = {0x02, 0x08, 0x80};

    mn_framer_push(&framer, bytes, sizeof(bytes));
    zassert_equal(mn_framer_next(&framer, &frame), -EBADMSG);
}

ZTEST(framing, test_errors_are_sticky)
{
    const uint8_t bad[] = {0xFF, 0x7F};

    mn_framer_push(&framer, bad, sizeof(bad));
    zassert_equal(mn_framer_next(&framer, &frame), -EMSGSIZE);

    /* A valid frame afterwards is not decoded: the stream has lost sync. */
    set_time_frame(&sent, 1, 1);
    const size_t n = encode(&sent, wire, sizeof(wire));

    mn_framer_push(&framer, wire, n);
    zassert_equal(mn_framer_next(&framer, &frame), -EMSGSIZE);
}

ZTEST(framing, test_encode_rejects_unterminated_string)
{
    sent.which_body = micnote_v1_Frame_error_tag;
    sent.body.error.code = micnote_v1_ErrorCode_ERROR_CODE_BUSY;
    memset(sent.body.error.detail, 'x', sizeof(sent.body.error.detail)); /* no NUL */
    zassert_equal(mn_frame_encode(&sent, wire, sizeof(wire)), -EINVAL);
}

ZTEST(framing, test_encode_rejects_small_buffer)
{
    set_time_frame(&sent, 1, 1);
    uint8_t small[4];

    zassert_equal(mn_frame_encode(&sent, small, sizeof(small)), -EINVAL);
}

/* ---- sealed frames (protocol section 3) ---------------------------------- */

/* A stand-in for the dispatcher's HMAC check: a tag is right if every byte
 * is the frame's length. Counts its calls. */
static int checks;

static int fake_check(void *ctx, const uint8_t *f, size_t len, const uint8_t tag[MN_FRAME_TAG_SIZE])
{
    ARG_UNUSED(ctx);
    ARG_UNUSED(f);
    checks++;
    for (size_t i = 0; i < MN_FRAME_TAG_SIZE; i++) {
        if (tag[i] != (uint8_t)len) {
            return -EBADMSG;
        }
    }
    return 0;
}

static size_t sealed(const micnote_v1_Frame *f, uint8_t *buf)
{
    const size_t n = encode(f, buf, MN_FRAME_MAX_WIRE);

    memset(&buf[n], (int)(uint8_t)n, MN_FRAME_TAG_SIZE);
    return n + MN_FRAME_TAG_SIZE;
}

ZTEST(framing, test_sealed_frames_a_byte_at_a_time)
{
    checks = 0;
    mn_framer_require_tags(&framer, fake_check, NULL);
    set_time_frame(&sent, 1, 100);
    size_t n = sealed(&sent, wire);

    set_time_frame(&sent, 2, 200);
    n += sealed(&sent, &wire[n]);
    int got = 0;

    for (size_t i = 0; i < n; i++) {
        zassert_equal(mn_framer_push(&framer, &wire[i], 1), 1);
        int r;

        while ((r = mn_framer_next(&framer, &frame)) == 1) {
            got++;
            assert_set_time(&frame, (uint32_t)got, 100U * (uint64_t)got);
        }
        zassert_equal(r, 0);
    }
    zassert_equal(got, 2);
    zassert_equal(checks, 2);
    zassert_equal(framer.len, 0);
}

ZTEST(framing, test_sealed_frame_with_a_wrong_tag_is_refused)
{
    mn_framer_require_tags(&framer, fake_check, NULL);
    set_time_frame(&sent, 1, 100);
    const size_t n = sealed(&sent, wire);

    wire[n - 1] ^= 1;
    zassert_equal(mn_framer_push(&framer, wire, n), n);
    zassert_equal(mn_framer_next(&framer, &frame), -EACCES);
    /* Sticky, like every framing error. */
    zassert_equal(mn_framer_next(&framer, &frame), -EACCES);
}

ZTEST(framing, test_hello_is_never_sealed)
{
    checks = 0;
    mn_framer_require_tags(&framer, fake_check, NULL);
    memset(&sent, 0, sizeof(sent));
    sent.req_id = 1;
    sent.which_body = micnote_v1_Frame_hello_tag;
    sent.body.hello.proto_version = 1;
    size_t n = encode(&sent, wire, sizeof(wire));

    /* A sealed frame right behind it is still checked. */
    set_time_frame(&sent, 2, 200);
    n += sealed(&sent, &wire[n]);
    zassert_equal(mn_framer_push(&framer, wire, n), n);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    zassert_equal(frame.which_body, micnote_v1_Frame_hello_tag);
    zassert_equal(checks, 0);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    assert_set_time(&frame, 2, 200);
    zassert_equal(checks, 1);

    /* Tags no longer required: a plain frame decodes. */
    mn_framer_require_tags(&framer, NULL, NULL);
    set_time_frame(&sent, 3, 300);
    n = encode(&sent, wire, sizeof(wire));
    zassert_equal(mn_framer_push(&framer, wire, n), n);
    zassert_equal(mn_framer_next(&framer, &frame), 1);
    assert_set_time(&frame, 3, 300);
}
