/* The three roles in this BabbleSim test, and the host side's helpers. */
#ifndef MICNOTE_BSIM_LINK_ROLES_H_
#define MICNOTE_BSIM_LINK_ROLES_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include <zephyr/bluetooth/conn.h>

#include <psa/crypto.h>

#include "micnote.pb.h"

void puck_main(void);
void host_main(void);
void stranger_main(void);

/* The puck's fixed device_id, as in DeviceInfo. */
extern const uint8_t puck_device_id[8];

/* ---- host_link.c: a central speaking the protocol ----------------------- */

/* Scans for a puck advertising the Micnote service and connects. Returns the
 * connection (a ref), and *sync_pending from its advertising. */
struct bt_conn *hl_connect(bool *sync_pending);
void hl_disconnect(struct bt_conn *conn);

/* Asks for an encrypted link; returns 0 or the security error. */
int hl_encrypt(struct bt_conn *conn);

/* Reads a characteristic of the service by UUID suffix (1 ctrl ... 4
 * status); returns the length read, or a negative ATT error / errno. */
int hl_read(struct bt_conn *conn, uint8_t suffix, uint8_t *out, size_t cap);

enum hl_transport { HL_L2CAP, HL_GATT };

/* Opens the byte stream: the L2CAP channel on `psm`, or GATT (subscribe to
 * data, write to ctrl). */
int hl_open(struct bt_conn *conn, enum hl_transport t, uint16_t psm);

/* Sends a request (req_id is filled in) and waits up to timeout_ms for the
 * next frame answering it; returns 0 with *resp, or -ETIMEDOUT. */
int hl_call(micnote_v1_Frame *req, micnote_v1_Frame *resp, uint32_t timeout_ms);
/* The next frame answering the last request (for Fetch's Chunk stream). */
int hl_next(micnote_v1_Frame *resp, uint32_t timeout_ms);
/* After Ok to Auth, or PairDone: every frame from now on is sealed with
 * keys from the link key and this link's nonces (protocol section 3). A
 * Hello, or a new stream, ends it. */
void hl_start_session(psa_key_id_t link_key, const uint8_t n_h[16], const uint8_t n_d[16]);
/* Bytes received since the stream opened. */
size_t hl_rx_bytes(void);
/* The last connection parameters the puck asked for and got (units of
 * 1.25 ms), 0 if none yet. */
void hl_interval(uint16_t *interval, uint16_t *latency);
/* The L2CAP channel's negotiated send MTU, or 0. */
uint16_t hl_l2cap_tx_mtu(void);

/* For the puck's error paths (host.c, step 5): raw bytes on the open
 * stream; finding the GATT handles without subscribing; a raw GATT write;
 * closing the L2CAP channel; a second channel; waiting for the puck to
 * drop the connection. */
int hl_send_raw(const uint8_t *data, size_t len);
void hl_gatt_find(struct bt_conn *conn);
int hl_gatt_write(struct bt_conn *conn, const uint8_t *data, size_t len);
void hl_l2cap_close(void);
int hl_open_second(struct bt_conn *conn, uint16_t psm);
bool hl_wait_disconnected(struct bt_conn *conn, uint32_t ms);

#endif /* MICNOTE_BSIM_LINK_ROLES_H_ */
