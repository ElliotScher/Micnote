// An action as the core reports it (actions.list@1, actions.move@1). The
// core owns its state (stage 4 §8, decided 2026-11-29): the app only asks
// for moves, and shows what comes back.
import 'package:micnote_core/micnote_core.dart';

/// How risky running it is: the core's judgement (the registry's), never the
/// draft's own claim. Sets the confirm button: high risk is held down.
enum Risk { low, medium, high }

/// The states in core/src/actions/lifecycle.hpp.
abstract final class ActionStates {
  static const draft = 'draft';
  static const editing = 'editing';
  static const confirming = 'confirming';
  static const pending = 'pending';
  static const executing = 'executing';
  static const done = 'done';
  static const undone = 'undone';
  static const failedRetryable = 'failed_retryable';
  static const failed = 'failed';
  static const discarded = 'discarded';

  /// Where the user can still change it.
  static const editable = {draft, editing, failed};
}

class ActionView {
  ActionView(this.json);

  final Map<String, Object?> json;

  int get id => json['id'] as int;
  int get item => json['item'] as int;
  int get recording => json['recording'] as int;
  String get connector => json['connector'] as String;
  String get type => json['type'] as String;
  String get state => json['state'] as String;
  int get revision => json['revision'] as int;
  int? get confirmedRevision => json['confirmed_revision'] as int?;
  String get idempotencyKey => json['idempotency_key'] as String? ?? '';
  String get author => json['author'] as String? ?? '';

  /// Null for an action type no connector has registered.
  Risk? get risk => switch (json['risk']) {
    'low' => Risk.low,
    'medium' => Risk.medium,
    'high' => Risk.high,
    _ => null,
  };

  Map<String, Object?> get draft =>
      json['draft'] as Map<String, Object?>? ?? const {};
  Map<String, Object?> get params =>
      draft['params'] as Map<String, Object?>? ?? const {};
  List<String> get missingFields =>
      (draft['missing_fields'] as List<Object?>? ?? const []).cast<String>();

  bool get editable => ActionStates.editable.contains(state);
}

/// Asks the core to move actions along their lifecycle.
class ActionMoves {
  ActionMoves(this.core);

  final CoreClient core;

  /// One move. `rev` is the revision on screen: a stale one is refused
  /// (CoreException code "stale_revision"), as is a move the state doesn't
  /// allow ("not_allowed") and confirming an unfinished draft
  /// ("invalid_draft").
  Future<ActionView> move(
    ActionView a,
    String move, {
    Map<String, Object?>? draft,
    Map<String, Object?>? result,
    String? error,
  }) async => ActionView(
    await core.call('actions.move@1', {
      'action': a.id,
      'move': move,
      'rev': a.revision,
      'draft': ?draft,
      'result': ?result,
      'error': ?error,
    }),
  );

  /// Saves the user's edit of the params as a new revision.
  Future<ActionView> edit(ActionView a, Map<String, Object?> params) {
    final missing = a.missingFields.where((f) => _blank(params[f])).toList();
    return move(
      a,
      'edit',
      draft: {...a.draft, 'params': params, 'missing_fields': missing},
    );
  }

  static bool _blank(Object? v) =>
      v == null ||
      (v is String && v.trim().isEmpty) ||
      (v is List && v.isEmpty);
}
