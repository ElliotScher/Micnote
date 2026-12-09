// What every connector provides (stage 4 §4.3). Connectors run in the app,
// in Dart (decided 2026-11-29): sign-in, the service's API, the editors. The
// core keeps the action's state and the record of every run.
import 'package:flutter/widgets.dart';

import 'action.dart';

/// One problem with a draft, for the editor to show by its field.
class FieldError {
  const FieldError(this.field, this.message);

  /// The params key ("to", "body_markdown"), or "" for the whole draft.
  final String field;
  final String message;
}

/// What the confirm sheet shows: exactly what will happen.
class ConfirmPreview {
  const ConfirmPreview({
    required this.headline,
    required this.body,
    this.warnings = const [],
  });

  /// "Send an email from me@… to jeff@…".
  final String headline;

  /// The payload as it will appear (the rendered message, the issue).
  final Widget body;

  /// Things to look at twice: a recipient outside your contacts, an
  /// approval, an attachment.
  final List<String> warnings;
}

/// What a run returned: ids and links for history and undo, no content.
class ExecutionResult {
  const ExecutionResult(this.result, {this.url});

  final Map<String, Object?> result;

  /// Where to see it (opened in the app, never a browser).
  final Uri? url;
}

/// A run that failed but may work if tried again (a timeout, a 5xx). Retrying
/// is safe: connectors check the service by the action's idempotency key
/// before doing it again.
class RetryableError implements Exception {
  const RetryableError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A read-only lookup the planner may ask for while drafting
/// ("contacts.lookup"); never changes anything.
typedef Fetcher = Future<Object?> Function(Map<String, Object?> item);

abstract interface class Connector {
  /// "email", "github", ...
  String get id;

  /// Its action types for the planner (docs/action-schema.md), registered
  /// with the core at start; null when the core has them built in.
  Map<String, Object?>? get definition;

  /// The lookups it answers, by name.
  Map<String, Fetcher> get fetchers;

  /// How long a run of this type waits, with Undo shown, before it really
  /// happens (email: 10 s); null for none.
  Duration? sendWindow(String type);

  /// The editor for this type; null to use the plain field editor.
  Widget? editor(
    ActionView action,
    ValueChanged<Map<String, Object?>> onParamsChanged,
  );

  /// Local and remote checks (the repository exists). Run again just before
  /// executing; the core also checks the draft's shape at confirm.
  Future<List<FieldError>> validate(ActionView action);

  Future<ConfirmPreview> preview(ActionView action);

  /// Does it. Throws RetryableError when trying again may work; anything
  /// else means it failed. `retry`: an earlier run's outcome isn't known,
  /// so check the service (by the idempotency key) before doing it again.
  Future<ExecutionResult> execute(ActionView action, {bool retry = false});

  /// Whether a done action of this type can be undone (closing an issue);
  /// a sent email or a submitted review can't.
  bool canUndo(String type);

  Future<void> undo(ActionView action, Map<String, Object?> result);
}

/// An editor that needs the room (a pull request's diff): the editor dialog
/// gives it most of the window, at a fixed height, and it scrolls itself.
abstract interface class WideEditor implements Widget {}
