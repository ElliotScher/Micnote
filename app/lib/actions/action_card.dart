// One action in the inbox: what it is, where it is in its life, and the
// buttons for the moves its state allows (the core refuses any other).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:micnote_core/micnote_core.dart';

import 'action.dart';
import 'action_editor.dart';
import 'confirm_sheet.dart';
import 'providers.dart';

class ActionCard extends ConsumerWidget {
  const ActionCard({super.key, required this.action});

  final ActionView action;

  static String stateLabel(String state) => switch (state) {
    ActionStates.draft => 'Draft',
    ActionStates.editing => 'Edited',
    ActionStates.confirming => 'Awaiting confirmation',
    ActionStates.pending => 'Sending soon',
    ActionStates.executing => 'Running',
    ActionStates.done => 'Done',
    ActionStates.undone => 'Undone',
    ActionStates.failedRetryable => 'Not done yet',
    ActionStates.failed => 'Failed',
    ActionStates.discarded => 'Discarded',
    _ => state,
  };

  Future<void> _do(
    BuildContext context,
    WidgetRef ref,
    Future<void> Function(ActionTools tools) step,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await step(await ref.read(actionToolsProvider.future));
    } on CoreException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _review(BuildContext context, ActionTools tools) async {
    // The core checks the whole draft as it confirms.
    final confirming = action.state == ActionStates.confirming
        ? action
        : await tools.moves.move(action, 'confirm');
    if (context.mounted) await showConfirmSheet(context, confirming, tools);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final missing = action.missingFields;
    final run = action.json['last_run'] as Map<String, Object?>?;
    final tools = ref.watch(actionToolsProvider).value;
    final canUndo =
        tools?.registry[action.connector]?.canUndo(action.type) ?? false;
    final s = action.state;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${action.connector}.${action.type}',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                if (action.risk == Risk.high)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Icon(
                      Icons.priority_high,
                      size: 16,
                      color: theme.colorScheme.error,
                      semanticLabel: 'High risk',
                    ),
                  ),
                Chip(
                  label: Text(stateLabel(s)),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final MapEntry(:key, :value) in action.params.entries)
              Text('$key: ${value is String ? value : '$value'}'),
            if (missing.isNotEmpty && action.editable)
              Text(
                'Still needed: ${missing.join(', ')}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            if (run?['error'] case final String why
                when s == ActionStates.failed ||
                    s == ActionStates.failedRetryable)
              Text(
                why,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            Wrap(
              spacing: 8,
              children: [
                if (action.editable)
                  TextButton(
                    onPressed: () => _do(
                      context,
                      ref,
                      (t) => showActionEditor(context, action, t),
                    ),
                    child: const Text('Edit'),
                  ),
                if ((action.editable && s != ActionStates.failed) ||
                    s == ActionStates.confirming)
                  FilledButton.tonal(
                    onPressed: () =>
                        _do(context, ref, (t) => _review(context, t)),
                    child: const Text('Review'),
                  ),
                if (s == ActionStates.failedRetryable)
                  FilledButton.tonal(
                    onPressed: () =>
                        _do(context, ref, (t) => t.runner.retry(action)),
                    child: const Text('Try again'),
                  ),
                if (s == ActionStates.done && canUndo)
                  TextButton(
                    onPressed: () =>
                        _do(context, ref, (t) => t.runner.undo(action)),
                    child: const Text('Undo'),
                  ),
                if (const {
                  ActionStates.draft,
                  ActionStates.editing,
                  ActionStates.confirming,
                  ActionStates.failed,
                  ActionStates.failedRetryable,
                }.contains(s))
                  TextButton(
                    onPressed: () => _do(
                      context,
                      ref,
                      (t) => t.moves.move(action, 'discard'),
                    ),
                    child: const Text('Discard'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
