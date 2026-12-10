// The confirm sheet (stage 4 §4.4), always shown (decided 2026-11-29): what
// will happen, exactly; warnings to look at twice; then Confirm, or for a
// high-risk action, a button held down. A send window counts down with
// Undo, and the sheet ends on what happened.
//
// Keyboard (stage 4 PR 7): Ctrl+Enter (⌘+Enter on Apple) confirms; for a
// high-risk action it has to be held, like the button. Esc goes back while
// reviewing, is Undo in the send window, and closes the sheet at the end.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:micnote_core/micnote_core.dart';

import 'action.dart';
import 'connector.dart';
import 'hold_button.dart';
import 'providers.dart';
import 'runner.dart';

/// Opens the sheet for an action the core has moved to `confirming`.
/// Returns the action as it ended up.
Future<ActionView?> showConfirmSheet(
  BuildContext context,
  ActionView action,
  ActionTools tools,
) => showModalBottomSheet<ActionView>(
  context: context,
  isScrollControlled: true,
  isDismissible: false,
  enableDrag: false,
  builder: (_) => ConfirmSheet(action: action, tools: tools),
);

enum _Phase { review, window, running, finished }

class ConfirmSheet extends StatefulWidget {
  const ConfirmSheet({super.key, required this.action, required this.tools});

  final ActionView action;
  final ActionTools tools;

  /// Whether the shortcut uses ⌘ rather than Ctrl.
  static bool get apple => switch (defaultTargetPlatform) {
    TargetPlatform.macOS || TargetPlatform.iOS => true,
    _ => false,
  };

  /// What the confirm shortcut is called on this platform.
  static String get shortcutName => apple ? '⌘+Enter' : 'Ctrl+Enter';

  @override
  State<ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<ConfirmSheet> {
  late ActionView _action = widget.action;
  late final Connector? _connector = widget.tools.registry[_action.connector];
  late final Future<ConfirmPreview>? _preview = _connector?.preview(_action);
  _Phase _phase = _Phase.review;
  String _message = '';
  Duration _left = Duration.zero;
  Completer<bool>? _window;
  Timer? _tick;
  final _hold = GlobalKey<HoldToConfirmButtonState>();
  // Ctrl/⌘+Enter went down on a high-risk action: the hold is on until
  // Enter comes up.
  bool _keyHold = false;

  static bool _enter(KeyEvent e) =>
      e.logicalKey == LogicalKeyboardKey.enter ||
      e.logicalKey == LogicalKeyboardKey.numpadEnter;

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (_keyHold && e is KeyUpEvent && _enter(e)) {
      _keyHold = false;
      _hold.currentState?.stop();
      return KeyEventResult.handled;
    }
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    final modifier = ConfirmSheet.apple
        ? keys.isMetaPressed
        : keys.isControlPressed;
    if (_enter(e) && modifier) {
      if (_phase != _Phase.review || _connector == null) {
        return KeyEventResult.ignored;
      }
      if (_hold.currentState case final hold?) {
        _keyHold = true;
        hold.start();
      } else {
        _go();
      }
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.escape) {
      switch (_phase) {
        case _Phase.review:
          _cancel();
        case _Phase.window:
          _recall();
        case _Phase.finished:
          Navigator.of(context).pop(_action);
        case _Phase.running:
          return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _tick?.cancel();
    if (_window case final w? when !w.isCompleted) w.complete(false);
    super.dispose();
  }

  Future<void> _cancel() async {
    try {
      final back = await widget.tools.moves.move(_action, 'cancel');
      if (mounted) Navigator.of(context).pop(back);
    } on CoreException catch (e) {
      setState(() => _message = e.message);
    }
  }

  Future<bool> _countDown(Duration window) {
    final w = Completer<bool>();
    _window = w;
    setState(() {
      _phase = _Phase.window;
      _left = window;
    });
    // Cancelled in dispose, so it never ticks once the sheet is gone.
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      setState(() => _left -= const Duration(seconds: 1));
      if (_left <= Duration.zero) {
        t.cancel();
        if (!w.isCompleted) w.complete(true);
      }
    });
    return w.future;
  }

  void _recall() {
    _tick?.cancel();
    if (_window case final w? when !w.isCompleted) w.complete(false);
  }

  // A high-risk action: held, then unlocked if the app lock is on.
  Future<void> _goHigh() async {
    final what = '${_action.connector}.${_action.type}';
    if (!await widget.tools.unlock(context, 'Confirm $what')) {
      if (mounted) {
        setState(() => _message = "Not done: Micnote wasn't unlocked.");
      }
      return;
    }
    await _go();
  }

  Future<void> _go() async {
    setState(() => _phase = _Phase.running);
    try {
      _action = await widget.tools.runner.run(_action, sendWindow: _countDown);
      _message = switch (_action.state) {
        ActionStates.done => 'Done.',
        ActionStates.confirming => 'Not sent: you pressed Undo.',
        _ => _failure(_action),
      };
    } on NotValid catch (e) {
      _message = 'Not done: $e';
    } on CoreException catch (e) {
      _message = 'Not done: ${e.message}';
    }
    if (mounted) setState(() => _phase = _Phase.finished);
  }

  static String _failure(ActionView a) {
    final run = a.json['last_run'] as Map<String, Object?>?;
    final why = run?['error'] as String? ?? 'it failed';
    return a.state == ActionStates.failedRetryable
        ? 'Not done yet: $why. You can try again.'
        : 'Failed: $why.';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final risk = _action.risk ?? Risk.high; // unknown: the careful choice
    final verb = _action.type.startsWith('send') ? 'send' : 'confirm';
    return Focus(
      autofocus: true,
      onKeyEvent: _key,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text("You're about to:", style: theme.textTheme.labelLarge),
              const SizedBox(height: 8),
              if (_connector == null)
                Text(
                  "This app can't do ${_action.connector} actions yet.",
                  style: TextStyle(color: theme.colorScheme.error),
                )
              else
                FutureBuilder<ConfirmPreview>(
                  future: _preview,
                  builder: (context, snap) {
                    if (snap.hasError) {
                      return Text("Couldn't show it: ${snap.error}");
                    }
                    final p = snap.data;
                    if (p == null) return const LinearProgressIndicator();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(p.headline, style: theme.textTheme.titleMedium),
                        const SizedBox(height: 12),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 320),
                          child: SingleChildScrollView(child: p.body),
                        ),
                        for (final w in p.warnings)
                          ListTile(
                            dense: true,
                            leading: Icon(
                              Icons.warning_amber,
                              color: theme.colorScheme.error,
                            ),
                            title: Text(w),
                          ),
                      ],
                    );
                  },
                ),
              const SizedBox(height: 16),
              ...switch (_phase) {
                _Phase.review => [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(onPressed: _cancel, child: const Text('Back')),
                      const SizedBox(width: 12),
                      if (_connector != null)
                        Tooltip(
                          message: risk == Risk.high
                              ? 'Or hold ${ConfirmSheet.shortcutName}'
                              : ConfirmSheet.shortcutName,
                          child: risk == Risk.high
                              ? HoldToConfirmButton(
                                  key: _hold,
                                  label: 'Hold to $verb',
                                  onConfirmed: _goHigh,
                                )
                              : FilledButton(
                                  onPressed: _go,
                                  child: const Text('Confirm'),
                                ),
                        ),
                    ],
                  ),
                  if (_message.isNotEmpty)
                    Text(
                      _message,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                ],
                _Phase.window => [
                  Row(
                    children: [
                      Expanded(child: Text('Sending in ${_left.inSeconds} s…')),
                      FilledButton.tonal(
                        onPressed: _recall,
                        child: const Text('Undo'),
                      ),
                    ],
                  ),
                ],
                _Phase.running => [const LinearProgressIndicator()],
                _Phase.finished => [
                  Text(_message),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      onPressed: () => Navigator.of(context).pop(_action),
                      child: const Text('Close'),
                    ),
                  ),
                ],
              },
            ],
          ),
        ),
      ),
    );
  }
}
