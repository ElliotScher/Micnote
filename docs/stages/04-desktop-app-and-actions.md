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
    github/{api.dart, issue_editor.dart, comment_editor.dart, pr_review_editor.dart, diff_view/, github_connector.dart}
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
- **EXECUTING:** runs in the Dart connector. It is in Dart, not core, because the HTTP clients and OAuth tokens live in the app. Core records `executions` and `audit` entries via `mn_call("actions.record_execution", …)`.
- **Idempotency:** `actions.idempotency_key` is a UUIDv7 created when the action is drafted. Each connector uses it as follows:
  - Email: a `Message-ID` derived from the key, checked against Sent before retrying.
  - GitHub: there's no native idempotency, so before retrying a create, search for an issue with the hidden marker `<!-- micnote:KEY -->` in the body.
  - Calendar: `iCalUID` = KEY.
- **Undo window:** for `send_email`, EXECUTING first enters `PENDING_SEND` for 10 s with a visible countdown and an Undo button. The API call happens only when the window ends. If the app quits during the window, the action goes back to CONFIRMING. It is never sent silently.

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
- **Risk badge:** for high risk, the button reads "Hold to send". Medium risk uses a normal "Confirm" button. Low-risk actions can be set to "skip confirm sheet" in settings; the default is still to show it.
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
- **Auth:** OAuth device flow, using a GitHub App or OAuth App owned by the project. The device flow suits desktop and mobile without a redirect server.
  - Scopes: `repo` (or fine-grained permissions if a GitHub App is used: Issues RW, Pull requests RW, Contents R).
  - The token goes to secure storage.
  - *Decision:* a GitHub App with user-to-server tokens is preferred (fine-grained, revocable). *Verify* that its device-flow support covers what we need.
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
- [x] M: inbox, transcript view, playback (`just_audio` with a custom source that streams decrypted Opus from core, or a decode-to-temp file in app data; *decided: a temp file*, §8). *Note:* the inbox and transcript view came with PR 1. Playback: the core's `recordings.audio@1` {recording} decrypts the recording and wraps it as Ogg Opus (the CLI's writer, no re-encoding) in `data_dir/playback/`, one at a time, and returns `{path, duration_ms}`; the folder is emptied when the core opens and closes. The app's player bar (`features/inbox/player.dart`: play/pause, a position slider) sits above the transcript and deletes the file when it closes. **Changed:** `media_kit` (libmpv) instead of `just_audio`, which has no Linux backend; media_kit plays Ogg Opus on every desktop. Linux builds need libmpv (`libmpv-dev`; CI installs it). Tested: in C++, the file and its replacement, a bad request, a missing or corrupt recording, paths outside the data folder, the store failing, an unwritable folder, no host key, and cleanup at close and after a crash; in the app with a fake player, playing, the position, seeking, pausing, the file deleted afterwards, and an error. Built and started on Linux. Still to do: hearing one played, and the iOS and Android builds of media_kit in CI
- [x] S: search. *Note:* a search box over the recordings list, searching what was said in every recording (the core's `search.query@1`, SQLite's full-text index) as you type; a hit opens its recording. What's typed becomes a query that can't be a syntax error: each word quoted, all of them required, the last one a prefix (`ftsQuery` in `state/providers.dart`; the form is checked against the real index in `store_test.cpp`). Results refresh when a new transcript arrives

**PR 3: action framework**
- [ ] M: action state machine, revisions autosave, confirm sheet, hold-to-confirm
- [ ] M: connector interface + registry + fetcher bridge
- [ ] S: queue + history screens
- [ ] S: no-external-launch lint + integration test

**PR 4: email**
- [ ] M: auth for Gmail (PKCE loopback) + Graph
- [ ] M: editor + validation + contact autocomplete
- [ ] M: MIME build, send, Sent append (SMTP), undo window
- [ ] M: IMAP/SMTP generic accounts

**PR 5: GitHub**
- [ ] M: device-flow auth, repo/label/assignee fetchers
- [ ] M: issue + comment editors and executors, idempotency marker, undo
- [ ] L: PR review editor (diff view, anchored comments, re-anchoring) + atomic REST submit

**PR 6: calendar and tasks (desktop APIs)**
- [ ] M: `create_event`, `create_reminder` editors and executors

**PR 7: polish**
- [ ] M: macOS and Windows builds pass the same end-to-end flows; keyboard shortcuts (⌘/Ctrl+Enter confirm, Esc cancel)
- [ ] S: accessibility pass (screen-reader labels, contrast, focus order)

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

## 8. Open questions
- SMP firmware update: in core (shared with the CLI) or via `mcumgr_flutter`? Leaning core, for one implementation everywhere.
- ~~Audio playback path (§5 PR 2)~~: decided 2026-11-28: **decrypt to a temporary file** in the app's own folder, deleted when playback stops (and any left over cleared at start), played with `just_audio` (*changed: `media_kit`*, which has a Linux backend; see PR 2). Simpler than streaming, and seeking works. The cost: a decrypted copy sits on disk, in the app's private folder, while it plays.
- *Decided 2026-11-28:* **pairing in the app is built now**, over USB, tested with the native_sim puck; BLE comes with stage 5. **OAuth apps** will be registered by the project's owner for GitHub, Gmail and Microsoft Graph.
- Should low-risk actions ever auto-run without confirmation? The default is no, and it stays a user setting at most.

## 9. Out of scope
- Mobile background sync and native calendar/reminders (stage 5).
- Installers and auto-update (stage 5b).
- Slack, Linear, Jira, Notion connectors (post-v1, same interface).
