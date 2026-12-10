#!/usr/bin/env python3
"""Writes seed inputs for the puck's link fuzzer (firmware/tests/fuzz).

Valid requests, hand-encoded from proto/micnote.proto's field numbers, in
both of the harness's modes (src/main.c): a stranger's raw byte stream, and
host_a's frame bodies, which the harness seals. Run it again if the
protocol's messages change:

    python3 firmware/tests/fuzz/make_corpus.py
"""

import pathlib
import struct

OUT = pathlib.Path(__file__).resolve().parent / "corpus"
HOST_A = bytes.fromhex("f35e5616160a30bf")
HOST_A_PUB = bytes.fromhex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
REC = 0x0000000100000001


def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def field(num: int, value) -> bytes:
    if isinstance(value, int):
        return varint(num << 3) + varint(value)
    return varint((num << 3) | 2) + varint(len(value)) + value


def frame(req_id: int, body_num: int, body: bytes) -> bytes:
    return field(1, req_id) + field(body_num, body)


def delimited(f: bytes) -> bytes:
    return varint(len(f)) + f


HELLO = frame(1, 2, field(1, 1) + field(2, HOST_A) + field(3, bytes(16)))
STRANGER_HELLO = frame(1, 2, field(1, 1) + field(2, bytes(8)) + field(3, bytes(16)))
REQUESTS = {
    "get_status": frame(3, 3, b""),
    "set_time": frame(4, 4, field(1, 1_790_000_000_000) + field(2, 599)),
    "list": frame(5, 5, field(1, 0)),
    "fetch": frame(6, 6, field(1, REC) + field(2, 0)),
    "fetch_resume": frame(7, 6, field(1, REC) + field(2, 3)),
    "ack": frame(8, 7, field(1, REC) + field(2, bytes(32))),
    "list_hosts": frame(9, 10, b""),
    "unpair": frame(10, 11, field(1, HOST_A)),
    "pair_begin": frame(11, 8, field(1, HOST_A_PUB) + field(2, b"x")),
    "auth": frame(12, 12, field(1, bytes(32))),
}


def main() -> None:
    OUT.mkdir(exist_ok=True)
    # Mode 0: a stranger, window shut (0x00) or open (0x02).
    (OUT / "stranger_hello").write_bytes(b"\x00" + delimited(STRANGER_HELLO))
    (OUT / "stranger_pairing").write_bytes(
        b"\x02"
        + delimited(HELLO)
        + delimited(REQUESTS["pair_begin"])
        + delimited(frame(13, 9, field(1, 1)))
    )
    (OUT / "known_id_wrong_proof").write_bytes(
        b"\x00" + delimited(HELLO) + delimited(REQUESTS["auth"]) + delimited(REQUESTS["list"])
    )
    # Mode 1: host_a's session; each record is [len LE16][body].
    for name, body in REQUESTS.items():
        (OUT / f"session_{name}").write_bytes(b"\x01" + struct.pack("<H", len(body)) + body)
    everything = b"".join(struct.pack("<H", len(b)) + b for b in REQUESTS.values())
    (OUT / "session_everything").write_bytes(b"\x01" + everything)
    print(f"{len(list(OUT.iterdir()))} seeds in {OUT}")


if __name__ == "__main__":
    main()
