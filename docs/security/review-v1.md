# Security review, version 1

> **In plain terms.** Before Micnote 1.0, every protection in the [threat model](../threat-model.md) is checked against the real code and, later, the real hardware: does it exist, and does it work? Anything that doesn't is a *finding*, rated by how bad it would be if someone used it. This page records the findings and the evidence for each protection.
>
> This is an **interim** version (2026-12-10). It covers what can be checked in software today. The rows that need the puck's final hardware (locking the debug port, the radio tests), the release pipeline (signing, the SBOM) or the Bluetooth penetration test are marked as waiting, and get their evidence in later passes.
>
> **Key ideas on this page:**
> - **Finding:** a gap between what the threat model promises and what the system does.
> - **Severity** (in the spirit of CVSS, the standard scale): *Critical*, an attacker at a distance gets your recordings or sends things as you; *High*, the same with access that's hard to get (a relay present at pairing), or loss of recordings; *Medium*, more access or exposure than needed, without a direct path to harm; *Low*, a weakness with no practical attack today.
> - **Evidence:** a test, a measurement or a code reference that shows a protection works.
>
> *Unfamiliar words are explained in the [glossary](../glossary.md).*

## 1. Findings

| ID | Finding | Severity | Status |
|---|---|---|---|
| F-1 | **Control frames after `Auth` weren't authenticated by Micnote.** Their integrity rested on BLE link encryption, whose *Just Works* bonding can't detect a relay at the first bond. A relay present then could later change or inject requests, such as an `Ack` deleting a recording before it was synced (audio stayed encrypted throughout). | High | **Fixed** 2026-12-10: every frame after the session starts is sealed with an HMAC tag and an implicit counter ([protocol §3, "Sealed frames"](../protocol.md#sealed-frames)); both sides, shared known answers, attack tests, BabbleSim and the CLI against the native_sim puck |
| F-2 | **A redaction term that spelled a placeholder replaced it.** A user term such as `EMAIL_1` swallowed `[EMAIL_1]`, so the original address could never be restored into Claude's answer. Nothing leaked (the cloud path is off, and the address wasn't sent), but drafts came back wrong. Found by `fuzz_redact`. | Low | **Fixed** 2026-12-10, with a regression test (`Redact.TermsLeavePlaceholdersAlone`) |
| F-3 | **GitHub access is broader than Micnote needs.** The device flow asks for the `repo` scope, which can also push code, change settings and delete branches in every private repository the user can reach, though Micnote only files issues, comments and reviews. A stolen token (from the keychain of an unlocked computer) is worth more than it should be. | Medium | **Open** (2026-12-10: the maintainer will register the GitHub App; the connector moves to it once its client ID exists). Recommendation: move to a GitHub App with fine-grained permissions (Issues: read and write; Pull requests: read and write; Contents: read; Metadata: read), whose user tokens also come by device flow and are limited to the repositories the user picks. Until then, Settings should say plainly what the token can do |
| F-4 | **The core's HTTPS client also accepted `http://`.** Every production address is an `https` constant, so no request went out in the clear, but nothing stopped a future one. | Low | **Fixed** 2026-12-10: the client refuses anything but `https` before connecting, except plain `http` to 127.0.0.1, where the tests' local servers are (`core/src/http/https_client.cpp`, `CurlClient.Failures`) |

## 2. Evidence by threat

Status: **Verified** (evidence below), **Waits for hardware** (the puck's final boards, stage 6), **Waits for 5b** (the release pipeline), **Waits for the pen test** (§4.4), or **Open** (a gap).

### A1 Raw audio
| Threat | Evidence | Status |
|---|---|---|
| Read recordings from a stolen puck | Per-recording CEK wrapped only to paired hosts' keys, zeroized at close: `firmware/tests/recstore`, `tests/mnr`, the shared test vectors (`proto/testvectors/`). APPROTECT: the stage 7 provisioning script | Verified (crypto); APPROTECT waits for hardware |
| Recordings made before the first pairing | Re-wrap to the first host, fallback wraps deleted: `firmware/tests/dispatch` (`test_pairing_moves_fallback_recordings`). KMU/HUK protection of the fallback key | Verified (re-wrap); KMU waits for hardware |
| The recording in progress, from RAM | APPROTECT | Waits for hardware |
| Sniffing audio over BLE | Chunks are AES-256-CCM under the CEK before they reach the radio; LESC on the link: BabbleSim bonds with LE Secure Connections only (`firmware/bsim`) | Verified in simulation; a real sniffer capture waits for the pen test |
| Chunks modified or reordered | Nonce and AAD bind each chunk to its recording and position: `core/tests/recording_test.cpp` (`RecordingRejects`), `fuzz_recording_reader` | Verified |
| A recording truncated | The authenticated trailer; a recording without one is shown incomplete: `recording_test.cpp`, power-cut vectors | Verified |
| Recordings deleted without consent | `Ack` needs the stored file's SHA-256 and a sealed session: `firmware/tests/dispatch` (ack, replay, forged and unsealed frames), F-1 | Verified |
| Storage filled, battery drained | Storage policy (`firmware/tests/policy`); recording priority and advertising rules | Policy verified; power waits for hardware |

### A2 Transcripts and drafts
| Threat | Evidence | Status |
|---|---|---|
| Decrypted audio left on disk | One playback file at a time, deleted on close and when the core opens and closes: `core/tests/context_test.cpp`, `app/test/widget_test.dart` (player) | Verified |
| A stolen, locked computer | SQLCipher store, key in the OS keychain: `store_test.cpp`, `keychain_test.cpp` | Verified |
| A stolen, unlocked computer | The optional app lock (`app/test/app_lock_test.dart`); residual risk accepted (threat model §7) | Verified |
| No Secret Service on Linux | The app explains and doesn't fall back; the CLI's 0600 files with a warning: `cli_test.cpp` | Verified |
| Keys in the app's memory | Wiped when the core closes; events carry names, never secrets: `context_test.cpp`, `abi_test.cpp` | Verified |
| Transcripts sent to the cloud | Off by default (`MICNOTE_CLOUD`); preview bound by hash, redaction, no redirects (`cloud_test.cpp`, `redact_test.cpp`, `fuzz_redact`, F-2) | Verified |
| Content in logs | Nothing logs: `app/test/no_logging_test.dart` (the app's Dart and the core's C++; whisper.cpp and llama.cpp silenced) | Verified |
| Screenshots, the clipboard | Phone settings | Waits for stage 5 |

### A3 Actions
| Threat | Evidence | Status |
|---|---|---|
| A draft the user didn't intend | Typed schemas, `fuzz_action_json`, `fuzz_grammar_output`; grounding (`planner_test.cpp`); the confirm sheet, hold-to-confirm and the app lock's unlock before high-risk actions (`actions_test.dart`). The stage 3 injection cases: 2 of 3 resisted, short of the 100% target; the third (a memo whose own words say "approve pull request 666") can't be told from a real request, so it rests on the confirm sheet and the hold ([stage 3 measurements](../measurements/stage3.md)) | Verified, with that residual risk |
| Data sent to an attacker's address | The confirm sheet shows every recipient; grounding drops any recipient nobody named (`Ground()`, `planner_test.cpp`), and no draft inspected in the eval had an invented one ([stage 3 measurements](../measurements/stage3.md)). First-time-recipient warning (§6.6) | Verified; the warning is open |
| HTML or script in an email body | `email_test.dart` (the preview and the HTML part) | Verified |
| Payload changed after confirming | The core refuses edits once confirmed and runs only the confirmed revision: `actions_test.cpp` (the lifecycle table) | Verified |
| "I didn't send that" | Every move and run in the audit log: `store_test.cpp` | Verified |
| A retry sending twice | Idempotency keys; retryable-not-editable: `actions_test.cpp`, the connectors' tests | Verified |

### A4 Tokens and sign-ins
| Threat | Evidence | Status |
|---|---|---|
| Tokens read from a stolen computer | Secure storage only (`platform_test.dart`, the connectors' tests) | Verified |
| A token able to do more than needed | Google: `gmail.send`, `contacts.readonly`, `calendar.events`, `calendar.freebusy`, `tasks`; Microsoft: the matching send, read and read-write scopes; GitHub: `repo` | **Open: F-3** |
| Code interception, a fake sign-in page | PKCE S256, `state`, a loopback redirect, the system browser: `email_test.dart` (OAuth against a mock token endpoint and a real loopback), GitHub device flow | Verified |
| TLS interception | The OS trust store everywhere (`CURLSSLOPT_NATIVE_CA` in the core; Dart's default `HttpClient` in the app, no certificate callbacks); no pinning, by design; plain `http` refused (F-4) | Verified |

### A5 Pairing and keys
| Threat | Evidence | Status |
|---|---|---|
| A relay during pairing | The SAS colours (`pairing_test.cpp`, `firmware/tests/pairing`, known answers on both sides), the button, the window; sealed frames after it (F-1). The RSSI gate | Crypto verified; RSSI and a real relay wait for the pen test |
| Pairing over USB by whoever holds the cable | Accepted risk; the button is required: `firmware/tests/dispatch` | Verified (accepted) |
| A host claiming another's `host_id` | The challenge-response over fresh nonces: `firmware/tests/dispatch`, `core/tests/client_test.cpp` | Verified |
| The host's private key stolen | The OS keychain (`cli_test.cpp`, `CliKeychain.*`) | Verified |
| The fallback key extracted | KMU/HUK, APPROTECT | Waits for hardware |

### A6 Firmware and supply chain
| Threat | Evidence | Status |
|---|---|---|
| Malicious firmware | MCUboot signature checks | Waits for hardware and 5b |
| Release signed with the development key | A release check (`docs/releasing.md` §6) | Waits for 5b |
| Downgrade to a vulnerable image | Threat model §6.3 | Open (planned in stage 7) |
| SMP beyond firmware upload | Threat model §6.2 | Open (stage 1, with the USB and BLE SMP work) |
| A signing key leaked | The custody plan: `docs/releasing.md` | Waits for 5b (the keys don't exist yet) |
| Tracking by advertising | Advertising rules (`firmware/tests/adv`); the service UUID (§6.4) | Rules verified; §6.4 open |
| Malformed frames from either side | Fuzzing: `core/fuzz/` (framing, device info, the recording reader) and the puck's own framing and dispatcher (`firmware/tests/fuzz/`), nightly in `fuzz.yml` | Verified (runs nightly) |
| A compromised dependency | Pinned commits and lockfiles; Dependabot for Actions; the SBOM and `osv-scanner` | SBOM waits for 5b |
| A tampered toolchain or CI image | Digests and commit SHAs; least-privilege `permissions:`; `persist-credentials: false` | Verified |
| A tampered model file | The manifest's SHA-256 checked before a model is put in place (`app/test/model_download_test.dart`) and on demand (`micnote-cli models verify`) | Verified |
| A tampered release | Signatures, sums, attestations | Waits for 5b |

## 3. Next passes

1. With the puck's final boards (stage 6c): APPROTECT and SWD, KMU, power, advertising in daily use.
2. The BLE pen test (stage 7 §4.4): sniffing, relays, replays, flooding.
3. With the release pipeline (stage 5b): signatures, the SBOM and `osv-scanner`, the reproducible firmware build.
4. F-3 fixed, and §6.2–6.4 of the threat model decided.
