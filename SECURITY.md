# Security policy

> **In plain terms.** If you find a way to break Micnote's security (to hear someone's recordings, read their transcripts, make the app do something they didn't confirm, or slip something into a release), please tell us privately first, so it can be fixed before anyone else learns how. This page says how to do that, what happens next, and what counts.
>
> *Unfamiliar words are explained in the [glossary](docs/glossary.md).*

## Reporting a vulnerability

Report it privately through GitHub: on the [repository's Security tab](https://github.com/ElliotScher/Micnote/security), choose **Report a vulnerability**. Only the maintainers can see the report, and the fix can be worked on there with you.

Please don't open a public issue, pull request or discussion about it until a fix is released.

A useful report says:
- what an attacker can do, and what they need first (physical access to the puck, being within radio range, a paired device, a crafted recording or memo);
- the version or commit, and the platform (puck board, OS, app build);
- steps to reproduce it, or a proof of concept. For a fuzzer crash, the crashing input and the target's name are enough.

## What happens next

| When | What |
|---|---|
| Within 3 days | We confirm we got the report. |
| Within 14 days | We tell you whether we can reproduce it, and how severe we rate it. |
| Within 90 days | A fix is released, or we agree a later date with you if the fix needs new hardware or a firmware update path. |

When the fix ships, we publish a GitHub security advisory crediting you, unless you'd rather not be named. Micnote has no bug bounty.

## Supported versions

Micnote hasn't reached 1.0. Until then, only the latest commit on `main` and the latest release get security fixes. A puck's firmware is updated from the app, so a fix to the firmware ships the same way.

## What's in scope

Anything that defeats a protection in the [threat model](docs/threat-model.md), for example:
- reading audio, transcripts or keys from a puck, the link to it, the app's database or its backups, without the user's unlocked device;
- pairing with someone's puck, or syncing from it, without their button press and colour check;
- making an action run that the user didn't confirm, or run with different contents from those they confirmed, including through words in a memo or a fetched email or pull request (prompt injection);
- sending anything to the cloud planner (switched off for now) that the user didn't preview, or that redaction should have hidden;
- a crash, hang or memory error in code that reads data from a puck, a service or a model (the fuzz targets in `core/fuzz/` show where);
- getting unsigned firmware, a tampered model file, or a modified release past its checks.

Out of scope:
- someone who already has the user's unlocked phone or computer: they can open the app like the user (the threat model's accepted risks, section 7);
- the security of Gmail, GitHub, Google, Microsoft or other services themselves;
- denial of service by radio jamming;
- findings that need a modified OS or a debugger attached to a development puck whose debug port isn't locked yet.

## Safe harbour

Research done in good faith, on your own devices and accounts, that follows this policy is welcome. We won't take legal action over it. Don't access other people's data, and stop and report as soon as you see any.
