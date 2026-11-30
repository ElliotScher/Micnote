// Running a confirmed action (stage 4 §4.2): checked again, then the send
// window if its type has one, then the connector's run, and the outcome
// reported to the core, which records it. Every step is a move the core
// allows or refuses.
import 'action.dart';
import 'connector.dart';
import 'registry.dart';

/// The last checks found problems: the action is back in editing.
class NotValid implements Exception {
  const NotValid(this.errors);

  final List<FieldError> errors;

  @override
  String toString() => errors.map((e) => e.message).join('; ');
}

/// Shows the send window and says whether to go ahead (false: the user
/// pressed Undo).
typedef SendWindow = Future<bool> Function(Duration window);

class ActionRunner {
  ActionRunner(this.moves, this.registry);

  final ActionMoves moves;
  final ConnectorRegistry registry;

  Connector _connector(ActionView a) =>
      registry[a.connector] ??
      (throw StateError('no ${a.connector} connector in this app'));

  /// Runs an action the user has just confirmed (it's in `confirming`).
  /// Returns it as it ends up: done, failed, failed_retryable, or back in
  /// confirming if the send window was recalled.
  Future<ActionView> run(ActionView a, {SendWindow? sendWindow}) async {
    final connector = _connector(a);
    // A fresh check: the repository may have gone since the draft.
    final errors = await connector.validate(a);
    if (errors.isNotEmpty) {
      await moves.move(a, 'cancel');
      throw NotValid(errors);
    }
    final window = connector.sendWindow(a.type);
    if (window != null && window > Duration.zero) {
      a = await moves.move(a, 'wait');
      final go = await (sendWindow ?? _noWait)(window);
      if (!go) return moves.move(a, 'recall');
      a = await moves.move(a, 'send');
    } else {
      a = await moves.move(a, 'start');
    }
    return _execute(connector, a);
  }

  /// Tries a failed_retryable action again.
  Future<ActionView> retry(ActionView a) async {
    final connector = _connector(a);
    return _execute(connector, await moves.move(a, 'retry'), retry: true);
  }

  /// Undoes a done action, if its connector can, then records it.
  Future<ActionView> undo(ActionView a) async {
    final connector = _connector(a);
    if (!connector.canUndo(a.type)) {
      throw StateError("a ${a.type} can't be undone");
    }
    final run = a.json['last_run'] as Map<String, Object?>?;
    await connector.undo(
      a,
      run?['result'] as Map<String, Object?>? ?? const {},
    );
    return moves.move(a, 'undo');
  }

  Future<ActionView> _execute(
    Connector connector,
    ActionView a, {
    bool retry = false,
  }) async {
    // Only the connector's run is caught: a report the core refuses must
    // not be taken for the run failing.
    final ExecutionResult done;
    try {
      done = await connector.execute(a, retry: retry);
    } on RetryableError catch (e) {
      return moves.move(a, 'fail_retryable', error: e.message);
    } on Object catch (e) {
      return moves.move(a, 'fail', error: '$e');
    }
    return moves.move(
      a,
      'succeed',
      result: {...done.result, if (done.url case final u?) 'url': '$u'},
    );
  }

  static Future<bool> _noWait(Duration _) async => true;
}
