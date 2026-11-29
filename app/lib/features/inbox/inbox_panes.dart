// The inbox's three panes: the recordings, what was said in one, and the
// actions drafted from it. Reading only; editing and confirming come with
// the action framework (stage 4 PR 3).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

String _clock(int ms) {
  final s = ms ~/ 1000;
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

class RecordingList extends ConsumerWidget {
  const RecordingList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final recordings = ref.watch(recordingsProvider);
    final selected = ref.watch(selectedRecordingProvider);
    return recordings.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text("Couldn't list the recordings: $e")),
      data: (list) => list.isEmpty
          ? const _Empty(
              icon: Icons.mic_none,
              text:
                  'No recordings yet. Record a memo on the puck, and it '
                  'appears here once it syncs.',
            )
          : ListView.builder(
              itemCount: list.length,
              itemBuilder: (context, i) {
                final r = list[i];
                final id = r['id'] as int;
                final start = r['start_unix_ms'] as int?;
                final when = start == null
                    ? 'Time unknown'
                    : DateTime.fromMillisecondsSinceEpoch(start)
                          .toLocal()
                          .toString()
                          .substring(0, 16);
                return ListTile(
                  selected: id == selected,
                  leading: const Icon(Icons.graphic_eq),
                  title: Text(when),
                  subtitle: Text(
                    '${_clock(r['duration_ms'] as int)} · ${r['state']}',
                  ),
                  onTap: () =>
                      ref.read(selectedRecordingProvider.notifier).select(id),
                );
              },
            ),
    );
  }
}

class TranscriptPane extends ConsumerWidget {
  const TranscriptPane({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = ref.watch(selectedRecordingProvider);
    if (id == null) {
      return const _Empty(
        icon: Icons.notes,
        text: 'Pick a recording to read what was said.',
      );
    }
    return ref
        .watch(transcriptProvider(id))
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => Center(child: Text("Couldn't read it: $e")),
          data: (t) => t == null
              ? const _Empty(
                  icon: Icons.hourglass_empty,
                  text: 'Not transcribed yet.',
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    for (final s
                        in (t['segments'] as List<Object?>)
                            .cast<Map<String, Object?>>())
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 56,
                              child: Text(
                                _clock(s['start_ms'] as int),
                                style: Theme.of(context).textTheme.labelSmall,
                              ),
                            ),
                            Expanded(child: SelectableText('${s['text']}')),
                          ],
                        ),
                      ),
                  ],
                ),
        );
  }
}

class ActionsPane extends ConsumerWidget {
  const ActionsPane({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = ref.watch(selectedRecordingProvider);
    if (id == null) {
      return const _Empty(
        icon: Icons.checklist,
        text: 'Drafted actions for a recording appear here.',
      );
    }
    return ref
        .watch(actionsProvider(id))
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => Center(child: Text("Couldn't list them: $e")),
          data: (list) => list.isEmpty
              ? const _Empty(
                  icon: Icons.inbox_outlined,
                  text: 'Nothing to do from this one (yet).',
                )
              : ListView(
                  padding: const EdgeInsets.all(8),
                  children: [for (final a in list) _ActionCard(action: a)],
                ),
        );
  }
}

class _ActionCard extends StatelessWidget {
  const _ActionCard({required this.action});

  final Map<String, Object?> action;

  @override
  Widget build(BuildContext context) {
    final draft = action['draft'] as Map<String, Object?>? ?? const {};
    final params = draft['params'] as Map<String, Object?>? ?? const {};
    final missing = (draft['missing_fields'] as List<Object?>? ?? const [])
        .cast<String>();
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${action['connector']}.${action['type']}',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            for (final MapEntry(:key, :value) in params.entries)
              Text('$key: ${value is String ? value : '$value'}'),
            if (missing.isNotEmpty)
              Text(
                'Still needed: ${missing.join(', ')}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40, color: Theme.of(context).colorScheme.outline),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center),
        ],
      ),
    ),
  );
}
