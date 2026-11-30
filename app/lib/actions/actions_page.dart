// Every action across recordings (stage 4 §4.9): "To do" is what waits on
// you; "History" is what ran, with its outcome. Links open in the app's own
// view (PR 4), never a browser.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../router.dart';
import '../state/providers.dart';
import 'action.dart';
import 'action_card.dart';

/// All actions, newest recording first; refreshed as they change.
final allActionsProvider = FutureProvider<List<ActionView>>((ref) async {
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    final type = next.value?['type'];
    if (type == 'action.changed' ||
        type == 'action.drafted' ||
        type == 'items.ready') {
      ref.invalidateSelf();
    }
  });
  final got = await core.call('actions.list@1');
  return [
    for (final a
        in (got['actions'] as List<Object?>).cast<Map<String, Object?>>())
      ActionView(a),
  ];
});

const _toDo = {
  ActionStates.draft,
  ActionStates.editing,
  ActionStates.confirming,
  ActionStates.pending,
  ActionStates.executing,
  ActionStates.failedRetryable,
  ActionStates.failed,
};

class ActionsPage extends ConsumerWidget {
  const ActionsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = ref.watch(allActionsProvider);
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Actions'),
          leading: BackButton(onPressed: () => context.go(Routes.home)),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'To do'),
              Tab(text: 'History'),
            ],
          ),
        ),
        body: all.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => Center(child: Text("Couldn't list them: $e")),
          data: (list) {
            final waiting = [
              for (final a in list)
                if (_toDo.contains(a.state)) a,
            ];
            final ran = [
              for (final a in list)
                if (a.json['last_run'] != null && !_toDo.contains(a.state)) a,
            ];
            return TabBarView(
              children: [
                waiting.isEmpty
                    ? const Center(child: Text('Nothing waiting on you.'))
                    : ListView(
                        padding: const EdgeInsets.all(8),
                        children: [
                          for (final a in waiting) ActionCard(action: a),
                        ],
                      ),
                ran.isEmpty
                    ? const Center(child: Text('Nothing has run yet.'))
                    : ListView(
                        children: [for (final a in ran) _HistoryRow(action: a)],
                      ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.action});

  final ActionView action;

  @override
  Widget build(BuildContext context) {
    final run = action.json['last_run'] as Map<String, Object?>? ?? const {};
    final at = run['finished_at'] as int? ?? run['started_at'] as int?;
    final when = at == null
        ? ''
        : DateTime.fromMillisecondsSinceEpoch(at)
              .toLocal()
              .toString()
              .substring(0, 16);
    final result = run['result'] as Map<String, Object?>? ?? const {};
    return ListTile(
      leading: Icon(switch (action.state) {
        ActionStates.done => Icons.check_circle_outline,
        ActionStates.undone => Icons.undo,
        _ => Icons.block,
      }),
      title: Text('${action.connector}.${action.type}'),
      subtitle: Text(
        [
          ActionCard.stateLabel(action.state),
          if (when.isNotEmpty) when,
          if (result['url'] case final String url) url,
        ].join(' · '),
      ),
    );
  }
}
