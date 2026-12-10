# Releasing Micnote

> **In plain terms.** A release is a finished version of Micnote that people install. Each installer is *signed*: stamped with a secret key only the project holds, so your computer or phone can check it really came from Micnote and wasn't changed on the way. This page lists every one of those keys, where each is kept, who can use it, and what to do if one is lost or stolen. It ends with the checklist run before a release goes public.
>
> Keys are the most valuable thing the project has: whoever holds the firmware key can make a puck run their software. So the rule throughout is that a key's master copy lives **offline** (on an encrypted USB drive and on paper, in a drawer), and the build servers only ever get a copy they need for signing, behind a manual approval.
>
> **Key ideas on this page:**
> - **Primary and subkey:** a master key kept offline that can create and revoke working keys (*subkeys*); only a subkey is ever put on a server.
> - **Custody:** who holds a key, where, and how it's backed up.
> - **Rotation:** replacing a key with a new one on a schedule or after a scare, without stranding the people who trust the old one.
> - **Revocation:** publicly declaring a key no longer trusted.
> - **The `release` environment:** the GitHub Actions setting that holds the signing secrets and makes every release wait for a person to approve it.
>
> *Unfamiliar words are explained in the [glossary](glossary.md).*

**Status (2026-12-10):** none of these keys or accounts exists yet. They're created in [stage 5b](stages/05b-distribution.md) PR 1 (the accounts) and [stage 7](stages/07-hardening.md) §4.3 (the key ceremony, which makes the production firmware keys). Until then, CI builds are unsigned and firmware is signed with MCUboot's public development key, which must never sign a release.

## 1. The keys

| Key | What it signs | Type | Master copy | Copy CI uses | Backed up |
|---|---|---|---|---|---|
| **Firmware (MCUboot)**, two: *active* and *backup* | Puck firmware images; the puck refuses anything else | ECDSA P-256 (`imgtool keygen -t ecdsa-p256`) | Offline: encrypted USB drive | The active key's private half, as the `release` environment secret `MCUBOOT_KEY` | A second encrypted USB drive, and paper (the PEM printed, in a separate place) |
| **Release GPG**: an offline primary + a signing subkey | Linux packages, `SHA256SUMS`, the apt and dnf repository metadata | Ed25519 | The primary, offline | The signing subkey only, as `GPG_SIGNING_KEY` (with `GPG_PASSPHRASE`) | The primary's revocation certificate, printed, stored apart from the key |
| **Apple** Developer ID Application + distribution certificate | The macOS app and dmg (then notarized); the iOS app | Apple's | Apple's portal, under the project's Apple ID (with two-factor) | A `.p12` export (`APPLE_CERT_P12`, `APPLE_CERT_PASSWORD`) and an App Store Connect API key (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`); iOS profiles through fastlane `match` in a private, encrypted repo | Apple can re-issue certificates; the `match` repo's passphrase is on paper |
| **Windows**: Azure Trusted Signing | The Windows app, its DLLs and the installer | A cloud HSM: the key can't be exported | Azure, under the project's account | A service principal allowed only to sign (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_CLIENT_SECRET`) | Nothing to back up: Azure holds it |
| **Android** upload key and APK release key | The Play upload (Google re-signs with Play App Signing); the APKs on GitHub Releases | RSA 4096 (`keytool`) | Offline, encrypted | `ANDROID_UPLOAD_KEYSTORE`, `ANDROID_RELEASE_KEYSTORE` and their passwords | Two encrypted copies. **A lost release key means existing APK installs can't be updated**: they'd have to uninstall and reinstall |
| **Sparkle** (macOS and Windows updates) | `appcast.xml`, which tells installed apps about updates | Ed25519 (Sparkle's `generate_keys`) | Offline | `SPARKLE_PRIVATE_KEY` | An encrypted copy and paper |

**Who:** the project's maintainer holds every master copy. A second trusted person should hold the paper backups (sealed), so that one person losing everything doesn't lose the project's ability to sign.

**Where CI keeps copies:** only in the GitHub Actions **`release` environment**, which requires a manual approval for every run, is limited to `v*` tags, and is used only by `release.yml`'s signing jobs. No signing secret is a repository-wide secret, and none is ever printed: workflows pass them to tools through files with `0600` permissions or stdin, deleted at the end of the job.

## 2. Making the keys

Done once, at the key ceremony (stage 7 §4.3), on an offline computer (a live USB system with networking off), with the encrypted drives prepared beforehand.

1. **Firmware:** `imgtool keygen -k fw-active.pem -t ecdsa-p256` and the same for `fw-backup.pem`. Both public keys go into MCUboot's configuration (two key slots, so the backup can take over: §3). Record each key's SHA-256 fingerprint in this document's history.
2. **GPG:** an Ed25519 primary with only the *certify* capability, a signing subkey that expires in two years, and a revocation certificate. Publish the public key (`docs/release-key.asc`) and its fingerprint in the README.
3. **Android:** `keytool -genkeypair -keyalg RSA -keysize 4096 -validity 10000` for each.
4. **Sparkle:** `generate_keys`; the public key goes in the macOS app's `Info.plist` (`SUPublicEDKey`) and the Windows build.
5. Copy each private key to both encrypted drives, print the paper backups, then wipe the offline computer.
6. Load the CI copies into the `release` environment from a trusted computer, and delete any local copies.

## 3. Rotation

| Key | When | How |
|---|---|---|
| Firmware | Only if compromised, or if the algorithm must change | Sign an update with the **backup** key that installs MCUboot settings trusting the backup and a *new* backup (the old active key is dropped). Every puck that takes the update stops accepting the old key. This is why both slots exist from day one: a puck that trusts only one key can never be moved off it |
| GPG signing subkey | Every two years (it expires), or if CI is compromised | Make a new subkey from the offline primary, publish the updated public key, update `GPG_SIGNING_KEY`. Old signatures still check against the old subkey until its expiry |
| Apple | When Apple's certificates expire (five years for Developer ID) | Renew in Apple's portal, export, update the secrets. Notarized old releases keep working |
| Azure | Nothing to rotate; renew the service principal's secret before it expires | |
| Android | The upload key can be reset through Google Play; the APK release key can't be changed for existing installs | Rotate the APK key only with Android's key rotation (APK Signature Scheme v3 lineage, `apksigner rotate`) |
| Sparkle | Only if compromised | Ship an update signed with the old key that carries the new public key, then switch |

## 4. If a key is lost or stolen

Treat a stolen key as an incident: stop releases (remove the key from the `release` environment), then:

| Key | Steps |
|---|---|
| Firmware | Rotate to the backup key at once (§3) and release the update. Tell users to update their pucks. A puck that never updates still trusts the stolen key, and the stolen key could sign software for it, so say so plainly in the advisory |
| GPG | Publish the primary's revocation certificate for the subkey (or, if the primary itself is lost, the whole key), make new keys, re-sign the current release |
| Apple | Revoke the certificate in Apple's portal (this also stops new installs of apps signed with it: re-sign and re-release first if you can) |
| Azure | Rotate the service principal's secret; review the signing log in Azure |
| Android | Reset the upload key through Play support; for the APK key, a v3 rotation signed with the old key if you still have it, otherwise users must reinstall |
| Sparkle | Release an update (signed with the old key, while it's still trusted) that switches to a new key |

Then publish a GitHub security advisory saying what happened, what was affected, and what users should do (`SECURITY.md`).

## 5. Making a release

1. On `main`, with CI green: set the version in `app/pubspec.yaml` and `firmware/VERSION` (the same `X.Y.Z`), update the changelog, and tag `vX.Y.Z`.
2. Pushing the tag starts `release.yml`. Approve its `release` environment jobs when the build jobs pass.
3. It makes a **draft** GitHub Release with every package, `SHA256SUMS`, its signature, the SBOM and the build attestations.
4. Run the checklist below on the draft's packages. Only then publish the release, the appcast and the repository metadata.

## 6. Release checklist

Run on each draft release; tick every box before publishing.

- [ ] Ubuntu 24.04 VM: `sudo apt install ./micnote_*.deb` → launch → the udev rule is there → pair over BLE and USB → sync → execute an action
- [ ] Fedora VM: `sudo dnf install ./micnote-*.rpm` → the same
- [ ] Any other distribution: the AppImage, `chmod +x` → run → install the USB rule through `pkexec` → the same
- [ ] macOS (a clean user account): open the dmg → drag to Applications → Gatekeeper passes without warnings (`spctl -a -vv`) → the same flow → Sparkle finds a staged newer test version
- [ ] Windows 11 VM: run the installer (no admin prompt) → SmartScreen shows the publisher's name → the same flow → WinSparkle's update test
- [ ] iPhone through TestFlight: install → pair (snapped on) → background auto-sync → an action
- [ ] Pixel through Play's internal track: the same; and the GitHub APK sideloaded on a second device
- [ ] `sha256sum -c SHA256SUMS`; `gpg --verify SHA256SUMS.asc`; `gh attestation verify` on each package
- [ ] Model download: interrupt it and resume; a corrupted file is rejected
- [ ] The puck updates from the bundled firmware; firmware with a wrong signature is refused by MCUboot
- [ ] The firmware in the release was signed with the production key, not MCUboot's development key (`imgtool verify -k fw-active.pub`)
