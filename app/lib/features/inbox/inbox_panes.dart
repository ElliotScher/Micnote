// The inbox's three panes: the recordings, what was said in one, and the
// actions drafted from it. Reading only; editing and confirming come with
// the action framework (stage 4 PR 3).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import 'player.dart';

String _clock(int ms) {
  final s = ms ~/ 1000;
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// The recordings, with a search box over what was said in them.
class RecordingList extends ConsumerStatefulWidget {
  const RecordingList({super.key});

  @override
  ConsumerState<RecordingList> createState() => _RecordingListState();
}

class _RecordingListState extends ConsumerState<RecordingList> {
  // Starts from the search kept in the app, so it survives the layout
  // switching between one pane and three.
  late final _text = TextEditingController(text: ref.read(searchTextProvider));

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final searching = ref.watch(searchTextProvider).trim().isNotEmpty;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: SearchBar(
            controller: _text,
            hintText: 'Search what was said',
            leading: const Icon(Icons.search),
            elevation: const WidgetStatePropertyAll(0),
            trailing: [
              if (searching)
                IconButton(
                  tooltip: 'Clear',
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    _text.clear();
                    ref.read(searchTextProvider.notifier).set('');
                  },
                ),
            ],
            onChanged: (t) => ref.read(searchTextProvider.notifier).set(t),
          ),
        ),
        Expanded(
          child: searching ? const _SearchResults() : const _Recordings(),
        ),
      ],
    );
  }
}

class _SearchResults extends ConsumerWidget {
  const _SearchResults();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(selectedRecordingProvider);
    return ref
        .watch(searchResultsProvider)
        .when(
          // Keep showing the last results while the next arrive.
          skipLoadingOnReload: true,
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => Center(child: Text("Couldn't search: $e")),
          data: (hits) => hits.isEmpty
              ? const _Empty(icon: Icons.search_off, text: 'Nothing found.')
              : ListView.builder(
                  itemCount: hits.length,
                  itemBuilder: (context, i) {
                    final h = hits[i];
                    final id = h['recording'] as int;
                    return ListTile(
                      selected: id == selected,
                      leading: const Icon(Icons.format_quote),
                      title: Text(
                        '${h['text']}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        'Recording $id, at ${_clock(h['start_ms'] as int)}',
                      ),
                      onTap: () => ref
                          .read(selectedRecordingProvider.notifier)
                          .select(id),
                    );
                  },
                ),
        );
  }
}

class _Recordings extends ConsumerWidget {
  const _Recordings();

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
    return Column(
      children: [
        PlayerBar(key: ValueKey(id), recording: id),
        const Divider(height: 1),
        Expanded(child: _transcript(context, ref, id)),
      ],
    );
  }

  Widget _transcript(BuildContext context, WidgetRef ref, int id) {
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
