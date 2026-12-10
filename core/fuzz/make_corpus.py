#!/usr/bin/env python3
"""Writes the fuzzers' seed corpora into core/fuzz/corpus/<target>/.

A fuzzer that starts from valid inputs reaches deep code in seconds; from
random bytes it may never get past the first check. Run it again after a
connector schema changes:

    python3 core/fuzz/make_corpus.py

fuzz_recording_reader and fuzz_frame_decode take proto/testvectors as a
second corpus directory instead (see docs/testing.md).
"""

import hashlib
import json
import pathlib
import struct

HERE = pathlib.Path(__file__).resolve().parent
CORPUS = HERE / "corpus"
CONNECTORS = HERE.parent / "src" / "planner" / "connectors"

# One valid params object per built-in action, in the registry's order
# (sorted by connector, then type): fuzz_grammar_output's second byte
# indexes this list.
PARAMS = {
    ("calendar", "create_event"): {
        "title": "Budget review",
        "start": "2026-11-27T10:00:00-05:00",
        "end": "2026-11-27T11:00:00-05:00",
        "attendees": ["jeff@example.com"],
        "location": "Room 4",
    },
    ("email", "send_email"): {
        "to": ["jeff@example.com"],
        "cc": ["maria@example.com"],
        "subject": "Budget review moved",
        "body_markdown": "Hi Jeff,\n\nThe review is now on **Thursday**.",
    },
    ("github", "comment"): {
        "repo": "ElliotScher/Micnote",
        "number": 12,
        "body_markdown": "Looks good to me.",
    },
    ("github", "create_issue"): {
        "repo": "ElliotScher/Micnote",
        "title": "Pairing times out",
        "body_markdown": "Pairing over USB times out after 30 s.",
        "labels": ["bug"],
    },
    ("github", "review_pr"): {
        "repo": "ElliotScher/Micnote",
        "number": 7,
        "verdict": "COMMENT",
        "summary_markdown": "Two small things.",
        "comments": [
            {"path": "src/main.c", "line": 3, "side": "RIGHT", "body_markdown": "Typo."},
            {"path": "src/main.c", "line": 4, "side": "LEFT", "body_markdown": "Why remove this?"},
        ],
    },
    ("tasks", "create_reminder"): {
        "title": "Buy milk",
        "due": "2026-11-27T18:00:00-05:00",
    },
}


def write(target: str, name: str, data: bytes) -> None:
    d = CORPUS / target
    d.mkdir(parents=True, exist_ok=True)
    (d / name).write_bytes(data)


def drafts() -> None:
    for (connector, type_), params in sorted(PARAMS.items()):
        draft = {
            "connector": connector,
            "type": type_,
            "schema_version": 1,
            "params": params,
            "rationale": "Said in the memo.",
            "confidence": 0.9,
            "missing_fields": [],
        }
        body = json.dumps(draft).encode()
        # First byte: bit 0 checks review comments against fuzz_action_json's diff.
        write("fuzz_action_json", f"{connector}_{type_}", b"\x01" + body)
        # The same draft with its first required field left for the user.
        first = next(iter(params))
        partial = dict(
            draft, params={k: v for k, v in params.items() if k != first}, missing_fields=[first]
        )
        write(
            "fuzz_action_json",
            f"{connector}_{type_}_missing",
            b"\x00" + json.dumps(partial).encode(),
        )


def model_answers() -> None:
    for index, (key, params) in enumerate(sorted(PARAMS.items())):
        answer = {"params": params, "rationale": "Said in the memo.", "confidence": "high"}
        write(
            "fuzz_grammar_output",
            f"answer_{key[0]}_{key[1]}",
            bytes([0, index]) + json.dumps(answer).encode(),
        )
        # Blanks, which FinishDraft drops into missing_fields.
        blank = {"params": {k: None for k in params}, "rationale": "", "confidence": "low"}
        write(
            "fuzz_grammar_output",
            f"blank_{key[0]}_{key[1]}",
            bytes([0, index]) + json.dumps(blank).encode(),
        )
    for path in sorted(CONNECTORS.glob("*.json")):
        write("fuzz_grammar_output", f"definition_{path.stem}", b"\x01" + path.read_bytes())


def redact() -> None:
    seeds = [
        (
            0,
            "Email jeff@example.com and call +1 555 123 4567 about Project Falcon.",
            ["Project Falcon", "Falcon"],
        ),
        (
            1,
            "Tell Jeff Park that the meeting on 2026-11-24 moved; Jeff agrees.",
            ["Jeff Park", "Jeff"],
        ),
        (
            0,
            "Token ghp_abcdefghijklmnopqrstuvwxyz0123 leaked; see "
            "https://user:pw@example.com/a/0123456789abcdef0123456789abcdef?x=1#frag",
            [],
        ),
        (0, "Square [EMAIL_1] brackets and (555) 123-4567, 555.123.4567, 3.14159265", ["EMAIL_1"]),
        (0, "-----BEGIN PRIVATE KEY----- AKIAIOSFODNN7EXAMPLE sk-proj-0123456789abcdef", []),
    ]
    for i, (flags, text, words) in enumerate(seeds):
        data = bytes([flags]) + text.encode()
        if words:
            data += b"\0" + b"\0".join(w.encode() for w in words)
        write("fuzz_redact", f"seed_{i}", data)


def ogg() -> None:
    # A SILK wideband 20 ms mono frame's TOC byte (config 9, code 0), then filler.
    packet = bytes([0x48]) + bytes(range(1, 40))
    marker = struct.pack("<HBI", 0xFFFF, 1, 1500)
    for frames in (1, 3, 60, 120):
        chunk = b"\x01" + b"".join(struct.pack("<H", len(packet)) + packet for _ in range(frames))
        if frames >= 60:
            chunk += marker
        # Header bytes: frame_ms, then rec_id (little-endian).
        write("fuzz_ogg_writer", f"audio_{frames}", bytes([20]) + struct.pack("<Q", 0x1234) + chunk)
    write(
        "fuzz_ogg_writer",
        "trailer",
        bytes([20]) + struct.pack("<Q", 1) + b"\x02" + struct.pack("<II", 0, 0),
    )


def main() -> None:
    drafts()
    model_answers()
    redact()
    ogg()
    count = sum(1 for _ in CORPUS.rglob("*") if _.is_file())
    digest = hashlib.sha256(
        b"".join(p.read_bytes() for p in sorted(CORPUS.rglob("*")) if p.is_file())
    )
    print(f"{count} seeds in {CORPUS} ({digest.hexdigest()[:12]})")


if __name__ == "__main__":
    main()
