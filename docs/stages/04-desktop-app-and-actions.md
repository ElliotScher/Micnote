# Stage 4: desktop app and in-app actions

> **In plain terms.** This stage builds the desktop app (Linux first, then macOS and Windows): pair and sync the puck, read and search transcripts, and review the drafted actions.
>
> Each kind of action gets its own **editor**: an email editor with recipients and a formatted body, an issue editor, a code-review screen showing the changes with the AI's suggested comments. You edit, then **confirm**. You see exactly what will happen, and for risky actions (sending email, approving code) you hold the button as a second check. The app then carries the action out itself, talking directly to the service (Gmail, Outlook, GitHub), and never sends you to a browser or another app to finish. Where possible you can **undo**: email waits 10 seconds before it really sends.
>
> Each service's code is a **connector**, and each connector provides the same parts: its action descriptions, read-only lookups (contacts, repositories), the editor, the checks, the "what will happen" preview, the code that executes it, and undo. Sign-in to each account happens once, inside the app (OAuth), and everything done is recorded in a permanent log.
>
> **Done when:** "email Jeff about X" and "review pull request #N" each go from recording to editor to confirm to done, without leaving the app.
>
> *Unfamiliar words are explained in the [glossary](../glossary.md); the whole system is explained without jargon in [How Micnote works](../how-it-works.md).*

## 1. Goal
Ship the Flutter desktop app, Linux first, then macOS and Windows. A user can pair a puck, sync it, read transcripts, and review, edit, confirm and **run actions entirely inside the app**. Each integration has its own editor, validator, preview, executor and (where the service allows it) undo. The app never hands work to another app, a compose sheet, `mailto:` or a browser to finish a task.

**Exit criterion (from PLAN.md):** "Email Jeff about X" and "review PR #N" each go recording → editor → confirm → executed, without leaving the app.

## 2. Depends on / unblocks
- **Depends on:** 2 (C ABI, store, jobs) and 3 (items, action drafts, registry).
- **Unblocks:** 5 (mobile reuses everything here except the platform bridges), 5b (packaging).

## 3. Deliverables
```
app/lib/
  main.dart, app.dart, router.dart
  core/            # FFI wrapper: MicnoteCore (isolate-safe), event stream, typed models (freezed)
  state/           # Riverpod providers
  features/
    onboarding/    # first run, models, privacy choices
    devices/       # pairing (SAS LED compare), status, firmware update
    inbox/         # recordings → transcript view (+ audio playback), items
    actions/       # queue, ActionScreen host, confirm sheet, result view, history
    settings/      # accounts, privacy, models, vocabulary, about
  connectors/
    connector.dart           # interface + registry
    email/{gmail.dart, graph.dart, smtp_imap.dart, email_editor.dart, email_connector.dart}
    github/{api.dart, auth.dart, said.dart, editors.dart, github_connector.dart, pr_review/}
    calendar/ tasks/         # desktop: Google/Graph; native EventKit/CalendarContract land in stage 5
  auth/            # OAuth (PKCE, loopback/embedded), GitHub device flow, token store
  util/{idempotency.dart, markdown.dart, redact_view.dart}
app/test/, app/integration_test/
```

## 4. Design detail

### 4.1 App architecture
- **State management:** Riverpod (code generation). Immutable models with `freezed`/`json_serializable`, generated from the core's JSON method schemas where practical.
- **FFI threading:** core calls go through `MicnoteCore`, which runs `mn_call` on a background isolate (`Isolate.run`) so the UI isolate never blocks.
  - Core events arrive on core threads. They are delivered with `NativeCallable.listener` (async callbacks, safe from any thread) into a `StreamController<CoreEvent>`. *Verified 2026-11-28:* a listener runs later, so it gets each event as a copy it frees (`MN_EVENTS_OWNED` in `mn_config.flags`); the pointer the core passes is otherwise gone by then.
  - ~~The secret-provider callbacks need synchronous answers, so they use `NativeCallable.isolateLocal`~~ *Changed 2026-11-28 (ABI 2):* that couldn't work. An `isolateLocal` callable aborts the process when called from another thread, and the core reads secrets on its job threads (a sync needs the puck's link key); `isolateGroupBound` is experimental, and `flutter_secure_storage` is asynchronous anyway. So the app hands the core every secret in `mn_config.secrets` when it opens, and the core keeps them in memory. When the core changes one (pairing), it emits `secrets.changed` with names only; the app reads the value with `secrets.get@1` and saves it. The app makes the database key itself (32 random bytes) and saves it before the first open, so a crash can't leave the database with a key nobody stored.
- **Navigation:** `go_router`. Deep links `micnote://action/<id>` are used by notifications in stage 5.
- **Design:** Material 3 with adaptive layouts. Desktop gets a three-pane layout (list / transcript / action); mobile gets a stacked layout.

### 4.2 Action lifecycle (state machine shared by all connectors)
```
            ┌────────── regenerate(instruction) ──────────┐
            ▼                                              │
 DRAFTED ──open──► EDITING ──confirm──► CONFIRMING ──ok──► EXECUTING ──► DONE ──undo──► UNDONE
    │                 │  ▲                   │ cancel           │
    │                 │  └───────────────────┘                  ├──► FAILED_RETRYABLE ──retry──► EXECUTING
    └──discard──► DISCARDED                                     └──► FAILED (editable: back to EDITING)
```
- **Revisions:** every edit is saved as a new `action_revisions` row, debounced, with `author=user`. Only the revision the user confirmed can be executed: `executions.rev` must equal the confirmed rev.
- **CONFIRMING** shows the confirm sheet (§4.4). Moving to EXECUTING requires a **fresh `validate()` pass** and, for high-risk actions, a hold-to-confirm gesture (1.5 s).
- **EXECUTING:** runs in the Dart connector. It is in Dart, not core, because the HTTP clients and OAuth tokens live in the app. ~~Core records `executions` and `audit` entries via `mn_call("actions.record_execution", …)`.~~ *As built (PR 3):* the core owns the states (§8). Every step is one `actions.move@1 {action, move, rev}` call, and the core allows only the moves in `core/src/actions/lifecycle.hpp`. In one transaction it updates the state, saves an edit as a revision, fixes the confirmed revision, opens or closes the `executions` row and writes an audit entry (ids and states, never the draft). `rev` is the revision on screen, so a move from a stale view is refused; confirming checks the whole draft against its schema (`Stage::kFinal`, and a review's comments against the diff kept with the item). A run reports its outcome with `succeed` (with what the service returned), `fail` or `fail_retryable`.
- **Idempotency:** `actions.idempotency_key` is a UUIDv7 created when the action is drafted. Each connector uses it as follows:
  - Email: a `Message-ID` derived from the key, checked against Sent before retrying.
  - GitHub: there's no native idempotency, so before retrying a create, search for an issue with the hidden marker `<!-- micnote:KEY -->` in the body.
  - Calendar: ~~`iCalUID` = KEY.~~ *As built (PR 6):* Google takes an event `id` we choose (`mn` + the key's hex) and refuses a second one with 409, which is read as "already made"; Graph takes `transactionId` = KEY and returns the first event for a repeat.
  - Tasks (PR 6): Microsoft To Do keeps the key as a hidden `linkedResource`, looked for before a retry; Google Tasks has nowhere hidden to put it, so a retry looks for a task with the same title and notes changed in the last day.
- **Undo window:** for `send_email`, EXECUTING first enters `PENDING_SEND` for 10 s with a visible countdown and an Undo button. The API call happens only when the window ends. If the app quits during the window, the action goes back to CONFIRMING. It is never sent silently. *As built:* the state is `pending` (moves `wait`, then `send` or `recall`); when the core opens, a `pending` action goes back to `confirming`, and one left `executing` becomes `failed_retryable` (its outcome isn't known; a retry checks the service by the idempotency key first). A `failed_retryable` action can be retried or discarded, never edited, so a retry can't do something different from what may already have happened.

### 4.3 Connector interface (`connectors/connector.dart`)
```dart
abstract interface class Connector {
  String get id;                                   // "email", "github", ...
  int get version;
  List<ActionTypeDef> get actionTypes;             // JSON schemas → registered with core planner
  Map<String, ContextFetcher> get fetchers;        // read-only lookups (planner.fetch)
  Future<List<Account>> accounts();                // connected accounts for this connector

  Widget editor(ActionDraft draft, ValueChanged<ActionDraft> onChanged);
  Future<List<FieldError>> validate(ActionDraft draft);         // local + remote checks (e.g. repo exists)
  Future<ConfirmPreview> preview(ActionDraft draft);            // human-readable summary + exact payload
  Future<ExecutionResult> execute(ActionDraft draft, ExecutionContext ctx); // ctx: idempotencyKey, cancel token
  Future<UndoResult>? undo(ExecutionResult result);             // null if not supported
}
```
- `ActionDraft` = `{actionId, type, rev, params (Map), missingFields, rationale, risk}`.
- Editors are typed per action type. Each editor converts between `params` and its form model, so the user never sees JSON. An "Advanced" tab shows the raw payload read-only, for transparency.
- **Registry:** `ConnectorRegistry` registers each enabled connector with core at startup (`planner.register_connector`) and answers `planner.fetch` events.

### 4.4 Confirm sheet
- **Header:** "You're about to: Send an email from elliot@… to jeff@…".
- **Body:** the exact payload rendered as it will appear (for email, the full rendered message; for a PR review, the verdict plus the number of comments, expandable).
- **Risk badge:** for high risk, the button reads "Hold to send". Medium risk uses a normal "Confirm" button. ~~Low-risk actions can be set to "skip confirm sheet" in settings; the default is still to show it.~~ *Changed 2026-11-29:* the sheet is always shown (§8).
- **Explicit warnings:**
  - recipients outside your domain or contacts ("not in your contacts");
  - attachments;
  - a PR **APPROVE** verdict;
  - any field changed by the planner after your last edit (that can't happen, but it's checked anyway).

### 4.5 Email connector
**Accounts:**
| Provider | Auth | Send | Contacts / context |
|---|---|---|---|
| Gmail | OAuth 2 PKCE, scopes `gmail.send` + `contacts.readonly` (+ `gmail.readonly` only if "check Sent for retry" is enabled) | `users.messages.send` with an RFC 2822 message, base64url | People API |
| Microsoft 365 / Outlook | OAuth 2 PKCE (MSAL-compatible), scopes `Mail.Send`, `Contacts.Read`, `offline_access` | Graph `POST /me/sendMail` | Graph contacts |
| Any other (Fastmail, iCloud, self-hosted) | IMAP/SMTP with an app password, stored in secure storage | SMTP submission (587 STARTTLS / 465), then IMAP `APPEND` to Sent | CardDAV (later) |

- **Libraries:** `enough_mail` (IMAP/SMTP/MIME) for the generic path and for building MIME for Gmail. The `googleapis` package or plain REST via `http`. *Verify* package health before adopting.

**Editor fields:**
- From: an account picker.
- To/Cc/Bcc: chips with autocomplete from `contacts.lookup`. Validation: email format, at least one recipient, and a warning for unknown addresses.
- Subject.
- Body: a markdown editor with live preview, sent as `multipart/alternative` (text + HTML rendered from markdown). There's an AI rewrite toolbar ("shorter", "more formal", "friendlier"), which calls `planner.redraft` and creates a new revision. The signature is appended from the account settings.
- Attachments: a file picker on desktop.
- Missing fields from the planner are highlighted (e.g. `to` empty because "Jeff" was ambiguous). The suggestions show the candidate contacts.

**Execute:** build the MIME message, wait out the undo window, send, and return `{provider, messageId, threadUrl?}`.
**Undo:** only during the window (not possible after sending).

### 4.6 GitHub connector
- **Auth:** OAuth device flow, using an OAuth App owned by the project. The device flow suits desktop and mobile without a redirect server.
  - Scope: `repo`.
  - The token goes to secure storage.
  - ~~*Decision:* a GitHub App with user-to-server tokens is preferred.~~ *Changed 2026-12-02:* an OAuth app (§8).
- **`create_issue` editor:** repo picker (search across the user's repos, with recent ones first), title, markdown body with preview, labels (fetched per repo), assignees, milestone. Execute: `POST /repos/{owner}/{repo}/issues`, with the body ending in the hidden idempotency marker. Undo: `PATCH state=closed, state_reason=not_planned` plus an optional comment.
- **`comment` editor:** target (issue or PR picker), markdown body. Execute: `POST /repos/{o}/{r}/issues/{n}/comments`. Undo: delete the comment.
- **`review_pr` editor** (the most complex screen):
  - **Layout:** a file tree on the left; a diff view on the right with unified/split toggle, syntax highlighting (`flutter_highlight` or `re_highlight`), and a choice of whitespace handling. Lazy-load large files.
  - **Comments:** the AI-drafted inline comments show as anchored cards on lines. Each one can be edited, deleted, moved (drag to another line), or turned into a suggestion block. "Add comment" works on any line.
  - **Summary** comment, a markdown editor.
  - **Verdict:** COMMENT / APPROVE / REQUEST_CHANGES, defaulting to whatever the planner chose, with COMMENT as a fallback.
  - **Stale diff check:** the PR's head SHA is pinned when the draft is made. If the PR has moved on, the editor shows "PR changed since draft" and offers to re-anchor (comments on lines that still exist are kept; the rest are flagged).
  - **Execute (GraphQL):**
    1. `addPullRequestReview` (pending, `commitOID` = the pinned SHA).
    2. `addPullRequestReviewThread` for each inline comment (path, line, side).
    3. `submitPullRequestReview` (event + body).

    On failure after step 1, delete the pending review (`deletePullRequestReview`) so no half-submitted review is left behind.
    *Alternative:* a single REST call, `POST /repos/{o}/{r}/pulls/{n}/reviews` with `comments[]` and `event`. It is atomic. **Prefer REST for atomicity**; use GraphQL only if REST can't express a comment type.
  - **Undo:** reviews can't be deleted after submission. "Dismiss" only applies to approvals and needs admin rights, so undo is not offered and the confirm sheet says so.

### 4.7 Calendar and tasks on desktop (minimal in this stage)
- `create_event` uses the Google Calendar API or Graph, with an editor for title, start/end + timezone, attendees, location/video link and notes. Native EventKit and CalendarContract arrive in stage 5.
- `create_reminder` uses Google Tasks or Microsoft To Do.
- *As built (PR 6):* both use the **email accounts' Google or Microsoft sign-in** (decided 2026-12-09), with more permissions asked for: Calendar events and free/busy, and Tasks, on Google; `Calendars.ReadWrite` and `Tasks.ReadWrite` on Graph. What was allowed is kept with the tokens (`scope`, since someone can untick one on Google's consent screen), and an account is used only for what it allows. One connected before this has none of it, and Settings shows **Reconnect** beside it, which signs in again as the same address and keeps its name and signature. IMAP/SMTP accounts have no calendar or tasks (CalDAV later). Each draft has an optional `account_id`, like an email's (`calendar.json`, `tasks.json`, no version change).

### 4.8 Auth and token storage
- **Desktop OAuth:** an embedded webview where available (`desktop_webview_window` / `webview_windows`). Fallback: the system browser plus a loopback redirect on `127.0.0.1:<random port>` with PKCE (RFC 8252).
  - Using the browser for the one-time account connection is acceptable; **running actions never leaves the app.**
  - Google may block embedded webviews for OAuth. If so, the loopback + system browser method is the compliant path (*verify*).
- **Mobile:** ASWebAuthenticationSession / Custom Tabs via `flutter_appauth` (stage 5).
- **Storage:** tokens are stored in `flutter_secure_storage` under the key `conn/<connector>/<account>`. Refresh tokens are rotated whenever a provider rotates them.
- **Error handling:** refresh is attempted on 401. If refresh fails, the account is marked as needing to reconnect, and the action goes to `FAILED_RETRYABLE` with a "Reconnect account" button.

### 4.9 Other screens
- **Devices:**
  - pairing wizard: scan → select puck → "Hold the button 5 s" → SAS color comparison (the colors shown large) → done;
  - status: battery, storage, firmware, last sync;
  - firmware update: from the bundled image (stage 5b) via MCUmgr over BLE/USB. Uses `mcumgr_flutter` on mobile, and SMP implemented in core on desktop (*decide*).
- **Inbox:**
  - recordings grouped by day, with a time-confidence badge;
  - transcript view with audio playback synced to the text (tap a segment to seek);
  - markers shown as separators;
  - full-text search (core FTS).
- **Actions queue:** pending drafts grouped by recording, with bulk discard, and a "Needs info" filter for drafts that have `missing_fields`.
- **History:** executed actions with links (opened in an in-app webview, not an external browser), undo where available, and audit details.
- **Privacy settings:** cloud on/off; API key; redaction rules (§3 of the planner doc); vocabulary list; "network activity" log showing every outbound host contacted in the last 30 days.

### 4.10 The no-external-launch guarantee
- The lint rule `avoid_url_launcher_in_connectors` (a custom lint via `custom_lint`) forbids importing `url_launcher` and `Process.run` inside `lib/connectors/**` and `lib/features/actions/**`.
- An integration test wraps the execution layer with a fake platform channel that fails the test if `launchUrl` or a share intent is invoked.
- The only allowed external launches are OAuth fallbacks (`lib/auth/**`, which needs the browser for the one-time sign-in) and "Open on GitHub" links in History, which open an in-app webview by default.

## 5. Task breakdown
**PR 1: foundation**
- [x] M: `MicnoteCore` wrapper (isolate calls, event stream, secret provider). *Note:* `app/packages/micnote_core/lib/src/core.dart`: `open` (with a `SecretStore`; makes and saves the database key the first time), `call`, `submit`, `cancel`, `close`, and `events`. Calls run on a background isolate. It needed ABI 2 (see §4.1): secrets handed over at open, and owned event copies. `dart test` runs it against the real library: calls and errors, events from a job's thread, reopening, a wrong key. Saving a secret the core changed is tested in C++ and runs for real once pairing exists (PR 2). The bindings now include `mn_config`, `mn_secret` and the `MN_` constants
- [x] M: Riverpod setup, router, theming, three-pane layout. *Note:* `app/lib/{app,router}.dart`, `state/providers.dart`, `features/shell/`, `features/inbox/inbox_panes.dart`. Riverpod 3 *without* code generation for now: a handful of providers doesn't need it. The core is behind a `CoreClient` interface, so widget tests use a fake. Opening the core isn't retried automatically, which Riverpod 3 does by default: a keychain that refuses mustn't be asked over and over, and "Try again" is the user's. Three panes from 1100 px wide (recordings / what was said / actions), two from 700, one below. The inbox reads real data (recordings, transcripts, drafts) and refreshes on the core's events; editing comes with PR 3. Built and run on Linux; `flutter_secure_storage` needs libsecret there, and a keyring service at run time (without one the start screen explains it). macOS will need the keychain entitlement (PR 7)
- [x] M: onboarding + settings skeleton. *Note:* `features/onboarding/onboarding_page.dart` (three steps: what Micnote does, that it all stays on the device, the models chosen for it and whether they're downloaded) and `features/settings/` (models, privacy, about). Downloading models in the app is stage 5b's; until then the models step says where each file goes and copies its address. The setting `app.onboarded` records that it's been seen

**PR 2: devices and inbox**
- [x] M: pairing wizard with SAS + status screen. *Note:* in the core, the job `devices.pair@1` {usb, name} (`core/src/jobs/pair_job.cpp`) does what `micnote-cli pair` does, and makes this computer's own key the first time, so pairing is the app's whole setup. It emits `pairing.sas` (the four colours) and `device.paired`; the link key reaches the app's secure storage through `secrets.changed`. Tested against the fake puck: a fresh pairing then a sync with the new key, re-pairing (same key, the name kept), not in pairing mode, a bad device key (the puck is told to cancel), the button not pressed, a full puck, and the key or the puck not being saved. In the app: `features/devices/` (the wizard as a dialog: plug in, hold the button, pick the port; the colours; done or why not, with Try again) and a Pucks screen (each puck, when it last synced, its firmware; Sync now). A puck has no name of its own, so a new one is called "Puck" plus the end of its ID. Ports are found under `/dev` on Linux and macOS and typed on Windows. Still to do with a real puck: one pairing through the app on the board
- [x] M: inbox, transcript view, playback (`just_audio` with a custom source that streams decrypted Opus from core, or a decode-to-temp file in app data; *decided: a temp file*, §8). *Note:* the inbox and transcript view came with PR 1. Playback: the core's `recordings.audio@1` {recording} decrypts the recording and wraps it as Ogg Opus (the CLI's writer, no re-encoding) in `data_dir/playback/`, one at a time, and returns `{path, duration_ms}`; the folder is emptied when the core opens and closes. The app's player bar (`features/inbox/player.dart`: play/pause, a position slider) sits above the transcript and deletes the file when it closes. **Changed:** `media_kit` (libmpv) instead of `just_audio`, which has no Linux backend; media_kit plays Ogg Opus on every desktop. libmpv isn't needed to build, only to play: media_kit opens it when the app starts (`libmpv2` on Debian/Ubuntu; CI installs `libmpv-dev`). NixOS's loader doesn't search the Nix profiles by name, so on Linux the app also looks in the user's and the system's profile `lib` folders (`LIBMPV_LIBRARY_PATH` overrides it). Without libmpv the app still runs, and the player says why it can't play. Tested: in C++, the file and its replacement, a bad request, a missing or corrupt recording, paths outside the data folder, the store failing, an unwritable folder, no host key, and cleanup at close and after a crash; in the app with a fake player, playing, the position, seeking, pausing, the file deleted afterwards, and an error. Built and started on Linux, with libmpv loaded from the NixOS profile. Still to do: hearing one played, and the iOS and Android builds of media_kit in CI
- [x] S: search. *Note:* a search box over the recordings list, searching what was said in every recording (the core's `search.query@1`, SQLite's full-text index) as you type; a hit opens its recording. What's typed becomes a query that can't be a syntax error: each word quoted, all of them required, the last one a prefix (`ftsQuery` in `state/providers.dart`; the form is checked against the real index in `store_test.cpp`). Results refresh when a new transcript arrives

**PR 3: action framework**
- [x] M: action state machine, revisions autosave, confirm sheet, hold-to-confirm. *Note:* the core: `core/src/actions/lifecycle.{hpp,cpp}` (the states and moves), `store::MoveAction`/`RecoverActions`/`LastExecution` (migration 0006 adds the confirmed revision), and `actions.move@1`; each action's JSON now has its risk (the registry's), confirmed revision, idempotency key and last run. A planner redraft the user asks for may replace their edits; nothing can once it's confirmed. Tested: every state and move against a table written out in the test, a whole life in the store (edits, confirm, cancel, the send window recalled and sent, a retry, undo), recovery at open, the audit log carrying no draft, every database call failing, and the API's refusals. The app: `lib/actions/` (`ActionMoves`, `ActionRunner`, the confirm sheet, `HoldToConfirmButton`, the editor that saves a revision a moment after typing stops and when it closes, and the inbox's action card with the buttons its state allows). The runner checks again before running, and a report the core refuses is never taken for a failed run. Until each type has its own editor (PRs 4-5), a plain one edits text and lists
- [x] M: connector interface + registry + fetcher bridge. *Note:* `lib/actions/connector.dart` (§4.3's interface, with a send window per type and `RetryableError`) and `registry.dart`: at start each connector's definition is registered, its lookups declared (`planner.lookups@1`), and each `planner.fetch` answered (`planner.fetch_result@1`); a lookup that throws is answered with its error, and a late answer the core refuses is dropped. No connectors yet: email and GitHub are PRs 4-5
- [x] S: queue + history screens. *Note:* `lib/actions/actions_page.dart`: "To do" (every action waiting on you, across recordings) and "History" (what ran: its outcome, when, its link)
- [x] S: no-external-launch lint + integration test. *Note:* `test/no_external_launch_test.dart` fails if the app's code (or the core package's Dart) has `url_launcher`, `launchUrl`, `mailto:`, `tel:`/`sms:`, a `Process.run` of `xdg-open`/`open`/`start`, or Android intents, or if a launching plugin is in `pubspec.lock` or registered with a desktop app. It checks itself against samples of each

**PR 4: email**
- [ ] M: auth for Gmail (PKCE loopback) + Graph. *In progress:* built and tested against a mock token endpoint and a real loopback redirect (`app/lib/connectors/oauth.dart`): PKCE S256 (checked against RFC 7636's published example), a one-off server on 127.0.0.1 that refuses any request without the sign-in's `state`, refresh with rotation saved, "reconnect" when the refresh token is revoked, and revocation at Google when an account is removed (best effort; Microsoft has no per-token revocation). The account's address comes from the ID token. Tokens live in secure storage under `conn/email/<address>` (`connectors/credentials.dart`); accounts' other details are the core setting `email.accounts`. The client IDs are given at build time (`--dart-define=MICNOTE_GOOGLE_CLIENT_ID=… MICNOTE_GOOGLE_CLIENT_SECRET=… MICNOTE_MICROSOFT_CLIENT_ID=…`); without one, Settings says that provider isn't set up in this build. Opening the browser to sign in is the app's one exception to never launching anything (`connectors/browser_signin.dart`, https only; the guard test allows that file alone). Still to do with the project's client IDs: one real sign-in with each provider
- [x] M: editor + validation + contact autocomplete. *Note:* `connectors/email/email_editor.dart`: the account to send from, To/Cc/Bcc as chips with suggestions from your contacts (Google's People API, Graph contacts; `contacts.dart`), the subject and the markdown body, with what the planner couldn't fill marked. The checks (`EmailConnector.validate`): an account, at least one recipient, real addresses, a subject and a message. The rewrite buttons (shorter, more formal, friendlier) are in every editor and ask the planner for a new revision. The confirm sheet warns about recipients not in your contacts and about Bcc. The contacts lookup and the accounts lookup answer the planner. Write/Preview: the preview (`markdown_preview.dart`) is drawn from the same parsed, cleaned markdown as the HTML part, so it can't show something the email won't. Attachments (decided 2026-11-29, §8): "Attach files" (the `file_selector` picker) records each file's name, path, size and SHA-256 in the draft, as a user-only field the planner can't touch. The confirm sheet lists them, and sending refuses a file that changed or went since it was attached. Size limits: 25 MB in all for Gmail and SMTP, about 3 MB for Outlook (Graph's sendMail takes files inline only up to there; bigger ones need an upload session, not built)
- [x] M: MIME build, send, Sent append (SMTP), undo window. *Note:* `connectors/email/mime.dart` builds RFC 5322 with `enough_mail` 3.0 (checked first: released October 2026, full pub score): multipart/alternative, text plus HTML from the markdown, the signature after "-- ", and a Message-ID from the action's idempotency key. The HTML is made safe whoever wrote the markdown: raw HTML can't get through, links are kept only for http, https and mailto, and images are dropped. Bcc is a header only where the service strips it (Gmail's API) or on the Sent copy; for SMTP it goes on the envelope. `senders.dart`: Gmail (`messages.send`, renewing the token once on a 401), Graph (`sendMail`; it sets its own Message-ID, so ours travels in `X-Micnote-Id`), and SMTP then IMAP `APPEND` to Sent (a failed copy doesn't fail the send). Failures are sorted: timeouts, 429, 5xx, SMTP 4xx and a sign-in to renew are retryable; the rest aren't. The 10 s send window with Undo is the framework's (PR 3). A retry looks in Sent first where it can: IMAP can, Gmail and Graph can't without a scope to read mail (we don't ask for one), so there a retry may send a second copy (§7). Still to do: one real send with each
- [x] M: IMAP/SMTP generic accounts. *Note:* Settings › Email accounts › Other: the address, an app password (kept in secure storage), the login if different, and the servers, guessed from the address (smtp./imap. and the domain; port 587 means STARTTLS, 465 and 993 TLS). Each account can be named ("work", which the planner matches), given a sender name and a signature, or removed. The SMTP and IMAP calls (`EnoughMailTransport`) are tested against a scripted mail server on 127.0.0.1 over TLS (`test/mail_transport_test.dart`, added with the 100% coverage rule, 2026-11-30); everything around them through a fake transport. Still to do: one send through a real server

**PR 5: GitHub**
- [ ] M: device-flow auth, repo/label/assignee fetchers. *In progress:* built and tested against a mock GitHub (`app/lib/connectors/github/auth.dart`, `api.dart`; `test/github_test.dart`). Connecting shows a short code, opens the browser once at github.com/login/device (through `browser_signin.dart`, still the only file allowed to), and waits: "slow down" lengthens the wait, and an expired or refused code, or Cancel, ends it with nothing kept. One account at a time: its login is the core setting `github.account`, its token in secure storage under `conn/github/<login>`. The client ID is given at build time (`--dart-define=MICNOTE_GITHUB_CLIENT_ID=…`); without it, Settings › GitHub says it isn't set up in this build. An OAuth app's token doesn't expire, so a 401 means "reconnect". Disconnecting forgets the token here; revoking it at GitHub needs the client secret, which an installed app can't keep, so Settings points to GitHub's own page. The lookups: `github.repos` (your 100 most recently pushed, asked once and kept, asked again after a failure) and `github.pr` (the pull request said, "PR 12" or "#12", in the one repository named, read as the CLI reads it: `said.dart`), with the CLI's caps and its shape plus `head_sha`. Labels, assignees and open milestones are read per repository for the editor. Still to do with the project's client ID: one real sign-in
- [x] M: issue + comment editors and executors, idempotency marker, undo. *Note:* `editors.dart`: the repository (your recent ones suggested as you type), the title, markdown with Write/Preview, labels and assignees as chips from the repository, and a milestone (a new user-only field, `milestone`, since only its number goes to GitHub; added to `github.json` without a version change). The comment editor: repository, number, text. The checks: connected, a repository that's `owner/name` and there (a GitHub that can't be reached doesn't block it: GitHub checks again), a one-line title, a number, a comment. Everything made ends with `<!-- micnote:KEY -->`; a retry looks for it first (your newest issues; the issue's comments, first and last page), so nothing is made twice. Undo: an issue is closed as not planned, a comment deleted. Errors are sorted for the runner: no answer, 429, a rate limit and 5xx can be tried again; 401 is "reconnect"; the rest are GitHub refusing. Still to do: one real run against `micnote-sandbox`
- [x] L: PR review editor (diff view, anchored comments, re-anchoring) + atomic REST submit. *Note:* `pr_review/`: the verdict, the summary, the changed files and the selected file's diff (built as it scrolls), with each comment as a card under its line. Tap a line to comment on it; a comment can be edited, deleted, moved ("Move", then tap the new line; it keeps its side where the line has one) or turned into a suggested change. The diff is the one kept with the item, which the core checks comments against at confirm (`diff_parse.dart` follows the core's rules in `diff.cpp`). When the editor opens it reads the pull request from GitHub: if none was kept, or it's the same version, GitHub's copy is kept (`items.set_context@1`, new); if it has moved on, a banner offers to move the comments to the new version (`reanchor.dart`: each follows its line's text to the nearest same line), and those that can't follow are listed to move or delete. The review is submitted in one call with its comments, on the kept version's commit. It can't be taken back, so it waits 10 s with Undo first, like an email. Not built (decided 2026-12-02, §8): split view, syntax highlighting, the whitespace option, and dragging (Move does it)

**PR 6: calendar and tasks (desktop APIs)**
- [x] M: `create_event`, `create_reminder` editors and executors. *Note:* `connectors/calendar/` and `connectors/tasks/`, each with a Google and a Microsoft service (`api.dart`). The event editor: the account, the title, the start and end (date and time pickers, in this device's zone, saved with its offset; moving the start keeps the length), people invited as chips with suggestions from your contacts, where, and notes. The reminder editor: the account, the title, when it's due (or not), the list (read from the service; the default one unless another is chosen), and notes. The checks: an account that allows it (or what to do about it), a title, a start and an end after it, real addresses, a due time that is one, and a list that exists (one that can't be read doesn't block it). The confirm sheet says invitations are emailed to those invited, and that Google Tasks keeps only the date. The planner's `calendar.free_busy` lookup is answered with the next two weeks' busy times. Undo deletes the event (those invited are told it's cancelled) or the task. Not built: a timezone picker (times are in this device's zone), recurring events, and choosing a calendar other than the main one. Tested against mocked Google and Graph (`test/calendar_tasks_test.dart`). Still to do: one real event and task with each

**PR 7: polish**
- [ ] M: macOS and Windows builds pass the same end-to-end flows; keyboard shortcuts (⌘/Ctrl+Enter confirm, Esc cancel). *Partial (2026-12-10):* the shortcuts are done (`lib/actions/confirm_sheet.dart`): Ctrl+Enter, or ⌘+Enter on macOS and iOS, confirms; for a high-risk action it has to be *held*, like the button, so the shortcut doesn't skip the deliberate second check. Esc is Back while reviewing, Undo in the send window, and Close at the end; it does nothing while an action runs. A tooltip on the button names the shortcut. Tested in `actions_test.dart` (keyboard group). Left: running the flows on macOS and Windows, which needs those machines (CI only builds them)
- [x] S: accessibility pass (screen-reader labels, contrast, focus order). *Note (2026-12-10):* every main screen (first run, the inbox with a recording open, actions, pucks, settings), in light and dark, and every editor and confirm preview (email, GitHub issue, comment and review, calendar, tasks), the confirm sheet and the pairing dialog, are checked against Flutter's guidelines: WCAG AA text contrast, every tap target named for a screen reader, and 48 px (Android) / 44 px (iOS) targets (`test/a11y.dart`, `test/accessibility_test.dart`). Fixed: the search bar had an unnamed tappable area (Flutter's `SearchBar` wraps its field in one), now merged into one named field; each transcript line was a separate 32 px selectable target, now one selection over the whole transcript with each line read as time then text; the hold-to-confirm button couldn't be reached with Tab at all (now focusable, with a focus ring, held with Space or Enter) and was 44 px tall (now 48)

## 6. Testing and verification
- **Widget tests:** each editor's validation and missing-field highlights; confirm-sheet content for each action type; hold-to-confirm; the undo countdown.
- **Connector unit tests** with recorded HTTP fixtures (`http_mock_adapter` or a fake `http.Client`): Gmail send, Graph sendMail, the SMTP flow against a local test server (`maildev`/GreenMail in CI), GitHub issue create/close, the review REST submit, and the 401 → refresh → retry path.
- **Integration tests** (`integration_test/`, Linux in CI, using a fake core):
  - full lifecycle DRAFTED → DONE for each type;
  - a network drop mid-execute → retry is idempotent (no duplicate issue or email);
  - the no-external-launch guard.
- **Live sandbox runs** (manual, before each release):
  - a test GitHub repo `micnote-sandbox`: issue, comment and review on a seeded PR;
  - a test mailbox: send, then verify it arrived and appears in Sent.
- **Exit demo:** record both memos from the exit criterion on the Thingy:53 → auto-sync in the desktop app → edit → confirm → done, with the app staying in the foreground the whole time.

## 7. Risks and mitigations
| Risk | Mitigation |
|---|---|
| Google OAuth verification is needed for `gmail.send` (a sensitive scope) for public distribution | Personal use and testers stay in "testing" mode (100 users); start the verification process before 5b; the IMAP/SMTP path works without Google review |
| The PR diff view performs poorly on big PRs | Virtualized list, lazy file loading, an "only files with comments" filter |
| Embedded webview OAuth gets blocked | Loopback + system browser method (one-time, at setup only) |
| `NativeCallable` threading pitfalls | All core→Dart traffic goes through `listener` callbacks, and there are no synchronous ones (ABI 2: secrets are handed over at open) |
| Users trust AI drafts too readily | Confirm sheet with explicit warnings; high-risk actions need hold-to-confirm; the draft's rationale is visible |
- **A retried email may be sent twice (Gmail, Outlook).** If the app closes mid-send, the outcome isn't known; IMAP accounts are checked in Sent by Message-ID first, but Gmail and Graph can't be without a scope to read mail, which Micnote doesn't ask for. *Mitigation:* the action is marked "not done yet", never retried by itself, and can't be edited first. For Gmail, `gmail.readonly` would close it (searching Sent needs it; `gmail.metadata` doesn't allow searches), at the cost of letting the app read all mail, which §4.5 offers only as an opt-in. A question for when the apps are registered.

## 8. Open questions
- ~~SMP firmware update: in core (shared with the CLI) or via `mcumgr_flutter`?~~ *Decided 2026-11-29:* **in the core**, one implementation shared with `micnote-cli`, over the links the core already has.
- ~~Audio playback path (§5 PR 2)~~: decided 2026-11-28: **decrypt to a temporary file** in the app's own folder, deleted when playback stops (and any left over cleared at start), played with `just_audio` (*changed: `media_kit`*, which has a Linux backend; see PR 2). Simpler than streaming, and seeking works. The cost: a decrypted copy sits on disk, in the app's private folder, while it plays.
- *Decided 2026-11-28:* **pairing in the app is built now**, over USB, tested with the native_sim puck; BLE comes with stage 5. **OAuth apps** will be registered by the project's owner for GitHub, Gmail and Microsoft Graph.
- *Decided 2026-11-29:* **attachments are in the draft, user-only.** An optional `attachments` field of `send_email` ({name, path, size, sha256} each), which the planner is never allowed to fill: left out of its grammar, dropped from its answers, removed from the draft it's shown, and carried into each new revision from the last. So the confirmed revision names exactly which bytes go, and the audit trail has them.
- ~~Should low-risk actions ever auto-run without confirmation?~~ *Decided 2026-11-29:* **never.** Every action shows the confirm sheet; low risk only means a plain Confirm button instead of hold-to-confirm. There is no setting to skip the sheet (this replaces §4.4's "skip confirm sheet" option).
- *Decided 2026-12-02 (PR 5):* **GitHub.** An **OAuth app** with the device flow and the `repo` scope (the one registration §8 above already calls for), not a GitHub App: simpler to register and use, and what Micnote does (issues, comments, reviews on your own repositories) needs `repo` either way. A review's comments are checked at confirm against the pull request **kept with its item**, which the app replaces when it re-anchors the review (`items.set_context@1 {item, pr}`; `items.list@1` now shows each item's `context` too); so the check stays strict after a re-anchor. In the diff view, **no syntax highlighting for now:** of the packages, `re_highlight` and `flutter_highlight` are unmaintained (2024, 2021) and `syntax_highlight` knows a handful of languages; colouring added and removed lines carries what a review needs. A unified view only, and **Move** instead of dragging a comment (it works by keyboard and screen reader too).
- *Decided 2026-11-29 (PR 3):* **an action's state lives in the core.** The core already keeps actions, revisions and the audit log; it owns the states of §4.2 and allows only their moves, which the app asks for one at a time. A crash can't leave an action executed without a record, and the mobile app gets the same rules. **Connectors run in the app, in Dart:** sign-in and token refresh, the Gmail, Graph and GitHub calls, and the editors, shared by desktop and mobile. The core records each execution and checks it was confirmed first. The CLI doesn't run actions.

## 9. Out of scope
- Mobile background sync and native calendar/reminders (stage 5).
- Installers and auto-update (stage 5b).
- Slack, Linear, Jira, Notion connectors (post-v1, same interface).
