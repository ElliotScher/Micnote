#include <string.h>

#include <zephyr/ztest.h>

#include "adv.h"

ZTEST(adv, test_payload_fits_and_parses_back)
{
    uint8_t ad[MN_ADV_MAX_LEN];
    bool pending = false;

    for (int p = 0; p < 2; p++) {
        const size_t n = mn_adv_payload(p == 1, ad);

        zassert_equal(n, 26, "flags 3 + UUID 18 + manufacturer data 5");
        zassert_true(n <= MN_ADV_MAX_LEN);
        zassert_true(mn_adv_parse(ad, n, &pending));
        zassert_equal(pending, p == 1);
    }
}

ZTEST(adv, test_payload_bytes)
{
    static const uint8_t want[26] = {
        0x02, 0x01, 0x06, /* flags */
        0x11, 0x07,       /* 128-bit UUIDs */
        0xb7, 0xaa, 0xa0, 0x1f, 0x29, 0x40, 0x5e, 0x8c,
        0x50, 0x4e, 0x00, 0x00, 0x06, 0xe6, 0x42, 0x44, /* 4442e606-0000-4e50-... */
        0x04, 0xff, 0xff, 0xff, 0x01,                   /* 0xFFFF, sync_pending */
    };
    uint8_t ad[MN_ADV_MAX_LEN];

    zassert_equal(mn_adv_payload(true, ad), sizeof(want));
    zassert_mem_equal(ad, want, sizeof(want));
}

ZTEST(adv, test_parse_rejects_others)
{
    uint8_t ad[MN_ADV_MAX_LEN];
    bool pending = true;
    const size_t n = mn_adv_payload(true, ad);

    /* Another UUID. */
    ad[5] ^= 1;
    zassert_false(mn_adv_parse(ad, n, &pending));
    ad[5] ^= 1;

    /* A field running past the end stops the parse. */
    zassert_false(mn_adv_parse(ad, 10, &pending));
    zassert_false(mn_adv_parse(ad, 0, &pending));

    /* Another company's data isn't our sync_pending. */
    ad[23] = 0x59;
    zassert_true(mn_adv_parse(ad, n, &pending));
    zassert_false(pending);
}

ZTEST(adv, test_uuid_among_others)
{
    /* Flags, then a 16-bit UUID list, then ours in an incomplete list. */
    uint8_t ad[31] = {0x02, 0x01, 0x06, 0x03, 0x03, 0x0f, 0x18, 0x11, 0x06};
    uint8_t ours[MN_ADV_MAX_LEN];
    bool pending;

    mn_adv_payload(false, ours);
    memcpy(&ad[9], &ours[5], 16);
    zassert_true(mn_adv_parse(ad, 25, &pending));
    zassert_false(pending);
}

ZTEST(adv, test_timings)
{
    const struct mn_adv_timing fast = mn_adv_timing(MN_ADV_FAST);
    const struct mn_adv_timing slow = mn_adv_timing(MN_ADV_SLOW);
    const struct mn_adv_timing off = mn_adv_timing(MN_ADV_OFF);

    zassert_equal(fast.interval_min * 625 / 1000, 30, "30 ms");
    zassert_equal(fast.duration_ms, 60000);
    zassert_equal(slow.interval_min * 625 / 1000, 1000, "1 s");
    zassert_equal(slow.duration_ms, 300000);
    zassert_true(fast.interval_max >= fast.interval_min && slow.interval_max >= slow.interval_min);
    zassert_equal(off.duration_ms, 0);
}

/* Hand-made advertisements: each odd field the parser must step over. */
ZTEST(adv, test_parse_odd_fields)
{
    uint8_t ours[31]; /* the most an advertisement holds */
    uint8_t uuid[16];
    uint8_t ad[64];
    bool pending;

    mn_adv_payload(true, ours);
    memcpy(uuid, &ours[5], 16); /* after the flags and the UUID field's header */

    /* The incomplete list (0x06) counts too, with ours second of two. */
    ad[0] = 33;
    ad[1] = 0x06;
    memset(&ad[2], 0xAB, 16);
    memcpy(&ad[18], uuid, 16);
    zassert_true(mn_adv_parse(ad, 34, &pending));
    /* Ours first of two: found, and the second isn't looked at. */
    memcpy(&ad[2], uuid, 16);
    memset(&ad[18], 0xAB, 16);
    zassert_true(mn_adv_parse(ad, 34, &pending));
    /* A UUID list whose length isn't whole UUIDs is skipped. */
    ad[0] = 16;
    ad[1] = 0x07;
    memcpy(&ad[2], uuid, 15);
    zassert_false(mn_adv_parse(ad, 17, &pending));
    /* Padding: a zero length ends it. */
    ad[0] = 0;
    zassert_false(mn_adv_parse(ad, 17, &pending));

    /* Manufacturer data: too short, or another company's. */
    static const uint8_t mfg[][7] = {
        {3, 0xFF, 0xFF, 0xFF, 0, 0, 0}, /* two bytes of data */
        {6, 0xFF, 0x59, 0x00, 1, 1, 0}, /* Nordic's ID, not the test one */
        {6, 0xFF, 0xFF, 0x00, 1, 1, 0}, /* first byte right, second not */
    };
    for (size_t i = 0; i < ARRAY_SIZE(mfg); i++) {
        memcpy(ad, mfg[i], sizeof(mfg[i]));
        pending = true;
        zassert_false(mn_adv_parse(ad, mfg[i][0] + 1U, &pending));
        zassert_false(pending, "%zu", i);
    }
}

ZTEST_SUITE(adv, NULL, NULL, NULL, NULL, NULL);
