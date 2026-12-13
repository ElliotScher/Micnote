/*
 * libFuzzer on the puck's link (stage 7 §4.1, fuzz_frame_decode_fw): the
 * real framing and dispatcher (firmware/app/src/proto_link), answering from
 * recordings and host slots on simulated flash, as the puck does for
 * whoever is at the other end of Bluetooth or USB.
 *
 * The first input byte picks who that is:
 *   bit 0 clear: a stranger. The rest is raw bytes on a fresh link, with
 *                the pairing window open if bit 1 is set (nobody presses
 *                the button, so no pairing completes).
 *   bit 0 set:   host_a, paired. The harness says Hello and proves itself
 *                with the stored link key, so the session is sealed; the
 *                rest is records of [length, 2 bytes LE][frame body], each
 *                sent as a correctly sealed frame. So the fuzzer reaches
 *                every handler a paired host can, without forging tags. A
 *                Hello among them goes out plain, as a host sends it, and
 *                ends the input: it ends the session.
 *
 * Oracles, beyond the sanitizers: whatever the puck sends back parses
 * (sealed, in the session) and answers a request; and a stranger never gets
 * a session.
 *
 * libFuzzer calls LLVMFuzzerTestOneInput from outside the simulated OS; it
 * hands the input to main()'s thread through an interrupt, as in Zephyr's
 * samples/subsys/debug/fuzz, and lets the simulation run until it's done.
 */
#include <errno.h>
#include <irq_ctrl.h>
#include <nsi_cpu_if.h>
#include <nsi_main_semipublic.h>
#include <string.h>

#include <zephyr/fs/fs.h>
#include <zephyr/fs/littlefs.h>
#include <zephyr/irq.h>
#include <zephyr/kernel.h>
#include <zephyr/settings/settings.h>
#include <zephyr/storage/flash_map.h>

#include <pb_decode.h>
#include <psa/crypto.h>

#include "dispatch.h"
#include "framing.h"
#include "hosts.h"
#include "keys.h"
#include "pairing.h"
#include "recstore.h"

#define MNT "/lfs"
#define DIR MNT "/rec"

FS_LITTLEFS_DECLARE_DEFAULT_CONFIG(lfs_cfg);
static struct fs_mount_t mnt = {
    .type = FS_LITTLEFS,
    .fs_data = &lfs_cfg,
    .storage_dev = (void *)PARTITION_ID(rec_partition),
    .mnt_point = MNT,
};

/* RFC 7748 section 6.1 Bob: test vectors' host_a. */
static const uint8_t host_pub[32] = {
    0xde, 0x9e, 0xdb, 0x7d, 0x7b, 0x7d, 0xc1, 0xb4, 0xd3, 0x5b, 0x61, 0xc2, 0xec, 0xe4, 0x35, 0x37,
    0x3f, 0x83, 0x43, 0xc8, 0x5b, 0x78, 0x67, 0x4d, 0xad, 0xfc, 0x7e, 0x14, 0x6f, 0x88, 0x2b, 0x4f};
static const uint8_t host_id[8] = {0xf3, 0x5e, 0x56, 0x16, 0x16, 0x0a, 0x30, 0xbf};
static const uint8_t n_h[16] = {0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a,
                                0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a, 0x5a};

static bool window_open;

static bool pairing_open(void)
{
    return window_open;
}

static struct mn_fallback_key fallback;
static struct mn_link_config cfg = {
    .rec_dir = DIR,
    .pairing_open = pairing_open,
    .fallback = &fallback,
};
static struct mn_link link;

/* ---- what the puck sends: parsed as a host would ------------------------ */

static struct mn_framer host_framer;
static micnote_v1_Frame resp;
static uint32_t last_req_id;
static bool check_ids; /* host_a's requests: their ids are known */
static int answers;
static bool host_sealed;
static psa_key_id_t host_rx;
static uint64_t host_rx_count;

static int host_check(void *ctx, const uint8_t *frame, size_t len,
                      const uint8_t tag[MN_FRAME_TAG_SIZE])
{
    ARG_UNUSED(ctx);
    return mn_frame_tag_verify(host_rx, host_rx_count++, frame, len, tag);
}

static int receive(const uint8_t *bytes, size_t len, void *ctx)
{
    ARG_UNUSED(ctx);
    while (len > 0) {
        const size_t took = mn_framer_push(&host_framer, bytes, len);

        bytes += took;
        len -= took;
        for (;;) {
            const int got = mn_framer_next(&host_framer, &resp);

            if (got < 0) {
                __builtin_trap(); /* the puck sent something unparseable */
            }
            if (got == 0) {
                break;
            }
            if (check_ids && resp.req_id != 0 && resp.req_id != last_req_id) {
                __builtin_trap(); /* an answer to a request never sent */
            }
            answers++;
        }
    }
    return 0;
}

/* ---- host_a, for the session mode --------------------------------------- */

static micnote_v1_Frame req;
static uint8_t wire[MN_FRAME_MAX_WIRE];
static psa_key_id_t host_tx;
static uint64_t host_tx_count;

/* req, sent plain (before the session) or sealed. */
static int send_req(pb_size_t tag, uint32_t req_id)
{
    req.req_id = req_id;
    req.which_body = tag;
    last_req_id = req_id;
    const int n = mn_frame_encode(&req, wire, sizeof(wire));

    if (n <= 0) {
        return -EINVAL;
    }
    return mn_link_rx(&link, wire, (size_t)n);
}

/* Hello and Auth as host_a; then both sides are sealed. */
static bool log_in(void)
{
    const int slot = mn_hosts_find(host_id);

    memset(&req, 0, sizeof(req));
    req.body.hello.proto_version = 1;
    memcpy(req.body.hello.host_id, host_id, 8);
    memcpy(req.body.hello.host_nonce, n_h, 16);
    if (send_req(micnote_v1_Frame_hello_tag, 1) != 0 ||
        resp.which_body != micnote_v1_Frame_hello_ack_tag) {
        return false;
    }
    uint8_t n_d[16];

    memcpy(n_d, resp.body.hello_ack.device_nonce, 16);
    memset(&req, 0, sizeof(req));
    if (mn_pair_proof(mn_hosts_link_key(slot), MN_PROOF_HOST, n_h, n_d, req.body.auth.host_proof) !=
            0 ||
        send_req(micnote_v1_Frame_auth_tag, 2) != 0 || resp.which_body != micnote_v1_Frame_ok_tag ||
        mn_session_keys(mn_hosts_link_key(slot), n_h, n_d, &host_tx, &host_rx) != 0) {
        return false;
    }
    host_sealed = true;
    mn_framer_require_tags(&host_framer, host_check, NULL);
    return true;
}

/* A frame body from the fuzzer, framed and sealed as host_a would. A Hello
 * goes out plain, as a host sends it, and ends the session: the puck answers
 * it plain and is unsealed from then on. Returns 1 then, since the rest of
 * the input would only be a stranger's bytes, which the other mode covers. */
static int send_sealed(const uint8_t *body, size_t len)
{
    /* Whatever req_id the body carries, its answers are to it. */
    micnote_v1_Frame peek = micnote_v1_Frame_init_zero;
    pb_istream_t in = pb_istream_from_buffer(body, len);
    const bool parsed = pb_decode(&in, micnote_v1_Frame_fields, &peek);
    const bool hello = parsed && peek.which_body == micnote_v1_Frame_hello_tag;

    last_req_id = parsed ? peek.req_id : 0;

    size_t n = 0;

    /* The varint length prefix. */
    size_t v = len;

    do {
        wire[n++] = (uint8_t)((v & 0x7F) | (v > 0x7F ? 0x80 : 0));
        v >>= 7;
    } while (v > 0);
    memcpy(&wire[n], body, len);
    n += len;
    if (hello) {
        host_sealed = false;
        mn_framer_require_tags(&host_framer, NULL, NULL);
        const int ret = mn_link_rx(&link, wire, n);

        return ret < 0 ? ret : 1;
    }
    if (mn_frame_tag(host_tx, host_tx_count++, wire, n, &wire[n]) != 0) {
        return -EIO;
    }
    n += MN_FRAME_TAG_SIZE;
    return mn_link_rx(&link, wire, n);
}

/* ---- one input ------------------------------------------------------------ */

static const uint8_t *fuzz_buf;
static size_t fuzz_len;
static K_SEM_DEFINE(fuzz_sem, 0, 1);

static void reset_host_side(void)
{
    psa_destroy_key(host_tx);
    psa_destroy_key(host_rx);
    host_tx = PSA_KEY_ID_NULL;
    host_rx = PSA_KEY_ID_NULL;
    host_tx_count = 0;
    host_rx_count = 0;
    host_sealed = false;
    mn_framer_init(&host_framer);
    answers = 0;
    last_req_id = 0;
    check_ids = false;
}

static void pair_host_a(void)
{
    psa_key_id_t d;
    psa_key_id_t link_key;
    uint8_t d_pub[32];
    uint8_t sas[4];

    if (mn_pair_key_generate(&d, d_pub) != 0 ||
        mn_pair_derive(d, d_pub, host_pub, host_id, cfg.device_info.device_id, n_h, n_h, &link_key,
                       sas) != 0 ||
        mn_hosts_add(host_id, host_pub, "host_a", link_key) < 0) {
        __builtin_trap(); /* the harness itself is broken */
    }
    psa_destroy_key(link_key);
    psa_destroy_key(d);
}

static void run_one(const uint8_t *data, size_t len)
{
    if (len == 0) {
        return;
    }
    /* An Unpair in an earlier input may have removed host_a. */
    if (mn_hosts_find(host_id) < 0) {
        pair_host_a();
    }
    reset_host_side();
    mn_link_init(&link, &cfg, receive, NULL);
    window_open = (data[0] & 2) != 0;

    if ((data[0] & 1) == 0) {
        (void)mn_link_rx(&link, data + 1, len - 1);
        if (link.sealed) {
            __builtin_trap(); /* a stranger got a session */
        }
    } else if (log_in()) {
        size_t at = 1;

        check_ids = true;
        while (len - at >= 2) {
            const size_t n = data[at] | (size_t)data[at + 1] << 8;

            at += 2;
            if (n > len - at || n > micnote_v1_Frame_size) {
                break;
            }
            if (send_sealed(&data[at], n) != 0) {
                break; /* the puck dropped the link, or a Hello ended the session */
            }
            at += n;
        }
    }
    mn_link_close(&link);
}

static void fuzz_isr(const void *arg)
{
    ARG_UNUSED(arg);
    k_sem_give(&fuzz_sem);
}

static void setup(void)
{
    const struct flash_area *fa;

    if (flash_area_open(PARTITION_ID(storage_partition), &fa) != 0 ||
        flash_area_flatten(fa, 0, fa->fa_size) != 0) {
        __builtin_trap();
    }
    flash_area_close(fa);
    if (flash_area_open(PARTITION_ID(rec_partition), &fa) != 0 ||
        flash_area_flatten(fa, 0, fa->fa_size) != 0) {
        __builtin_trap();
    }
    flash_area_close(fa);
    if (settings_subsys_init() != 0 || psa_crypto_init() != PSA_SUCCESS ||
        mn_keys_fallback(&fallback) < 0 || fs_mount(&mnt) != 0 || mn_recstore_init(DIR) != 0 ||
        mn_hosts_init() != 0) {
        __builtin_trap();
    }
    cfg.device_info.proto_version = 1;
    memcpy(cfg.device_info.device_id, (const uint8_t[]){1, 2, 3, 4, 5, 6, 7, 8}, 8);
    strcpy(cfg.device_info.board, "native_sim");
    pair_host_a();

    /* One recording for List and Fetch to find, wrapped to host_a. */
    static struct mn_rec rec;
    static struct mn_rec_params p;
    static struct mn_rec_secrets s;
    uint8_t packet[40];

    p.rec_id = 0x0000000100000001ULL;
    p.frame_ms = 20;
    p.start_boot = 1;
    p.n_recipients = 1;
    memcpy(p.recipients[0].pub, host_pub, 32);
    memcpy(p.recipients[0].host_id, host_id, 8);
    memset(&s, 7, sizeof(s));
    if (mn_rec_open(&rec, DIR, &p, &s) != 0) {
        __builtin_trap();
    }
    for (int i = 0; i < 120; i++) {
        memset(packet, i, sizeof(packet));
        if (mn_rec_append(&rec, packet, sizeof(packet)) != 0) {
            __builtin_trap();
        }
    }
    if (mn_rec_close(&rec) != 0) {
        __builtin_trap();
    }
}

int main(void)
{
    setup();
    IRQ_CONNECT(CONFIG_ARCH_POSIX_FUZZ_IRQ, 0, fuzz_isr, NULL, 0);
    irq_enable(CONFIG_ARCH_POSIX_FUZZ_IRQ);
    for (;;) {
        k_sem_take(&fuzz_sem, K_FOREVER);
        run_one(fuzz_buf, fuzz_len);
    }
    return 0;
}

NATIVE_SIMULATOR_IF int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    static bool started;

    if (!started) {
        nsi_init(0, NULL);
        started = true;
    }
    fuzz_buf = data;
    fuzz_len = size;
    hw_irq_ctrl_set_irq(CONFIG_ARCH_POSIX_FUZZ_IRQ);
    nsi_exec_for(k_ticks_to_us_ceil64(CONFIG_ARCH_POSIX_FUZZ_TICKS));
    return 0;
}
