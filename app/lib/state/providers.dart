// The app's state (Riverpod). The core is opened once, at start; everything
// else reads it from here, so a test can put a fake core in its place.
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:micnote_core/micnote_core.dart';
import 'package:path_provider/path_provider.dart';

import '../core/secure_secret_store.dart';

Duration? _never(int retryCount, Object error) => null;

/// The core, opened in the app's support directory with secrets from secure
/// storage. An error here is shown on the start screen, never a crash, and
/// isn't retried by itself (Riverpod would, by default): the start screen's
/// "Try again" does that, so a keychain that refuses isn't asked over and over.
final coreProvider = FutureProvider<CoreClient>(retry: _never, (ref) async {
  final support = await getApplicationSupportDirectory();
  final core = await MicnoteCore.open(
    dataDir: support.path,
    modelsDir: '${support.path}${Platform.pathSeparator}models',
    secrets: SecureSecretStore(),
  );
  ref.onDispose(core.close);
  return core;
});

/// The core's events, as they come.
final coreEventsProvider = StreamProvider<Map<String, Object?>>((ref) async* {
  final core = await ref.watch(coreProvider.future);
  yield* core.events;
});

/// Whether the first-run screens have been seen (the setting `app.onboarded`).
final onboardedProvider = FutureProvider<bool>((ref) async {
  final core = await ref.watch(coreProvider.future);
  final got = await core.call('settings.get@1', {'key': 'app.onboarded'});
  return got['value'] == true;
});

/// The recordings, newest first; refreshed when one arrives or changes.
final recordingsProvider = FutureProvider<List<Map<String, Object?>>>((
  ref,
) async {
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    final type = next.value?['type'];
    if (type == 'recording.new' ||
        type == 'transcript.ready' ||
        type == 'items.ready') {
      ref.invalidateSelf();
    }
  });
  final got = await core.call('recordings.list@1');
  return (got['recordings'] as List<Object?>).cast<Map<String, Object?>>();
});

/// The models this device would use, and which are downloaded.
final modelsProvider = FutureProvider<Map<String, Object?>>((ref) async {
  final core = await ref.watch(coreProvider.future);
  return core.call('models.list@1');
});

/// The recording open in the middle pane, if any.
final selectedRecordingProvider = NotifierProvider<SelectedRecording, int?>(
  SelectedRecording.new,
);

class SelectedRecording extends Notifier<int?> {
  @override
  int? build() => null;

  void select(int? id) => state = id;
}

/// One recording's transcript; null if it has none yet.
final transcriptProvider = FutureProvider.family<Map<String, Object?>?, int>((
  ref,
  id,
) async {
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    if (next.value?['type'] == 'transcript.ready' &&
        next.value?['recording'] == id) {
      ref.invalidateSelf();
    }
  });
  try {
    return await core.call('transcripts.get@1', {'recording': id});
  } on CoreException catch (e) {
    if (e.status == CoreStatus.notFound) return null;
    rethrow;
  }
});

/// One recording's drafted actions.
final actionsProvider = FutureProvider.family<List<Map<String, Object?>>, int>((
  ref,
  id,
) async {
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    final type = next.value?['type'];
    if (type == 'items.ready' ||
        type == 'action.drafted' ||
        type == 'action.changed') {
      ref.invalidateSelf();
    }
  });
  final got = await core.call('actions.list@1', {'recording': id});
  return (got['actions'] as List<Object?>).cast<Map<String, Object?>>();
});

/// The paired pucks; refreshed when one is paired or synced.
final devicesProvider = FutureProvider<List<Map<String, Object?>>>((ref) async {
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    final type = next.value?['type'];
    if (type == 'device.paired' ||
        (type == 'job.done' && next.value?['kind'] == 'sync')) {
      ref.invalidateSelf();
    }
  });
  final got = await core.call('devices.list@1');
  return (got['devices'] as List<Object?>).cast<Map<String, Object?>>();
});

/// What the user typed in the search box; empty when not searching.
final searchTextProvider = NotifierProvider<SearchText, String>(SearchText.new);

class SearchText extends Notifier<String> {
  @override
  String build() => '';

  void set(String text) => state = text;
}

/// Turns typed words into a full-text query that can't be a syntax error:
/// each word quoted (so `don't`, `budget-2026` or `NOT` are just words), all
/// of them required, and the last one a prefix, so results come while
/// typing. Null when there's nothing to search for.
String? ftsQuery(String text) {
  final words = text
      .split(RegExp(r'\s+'))
      .map((w) => w.replaceAll('"', ''))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return null;
  return [
    for (final (i, w) in words.indexed)
      i == words.length - 1 ? '"$w"*' : '"$w"',
  ].join(' ');
}

/// The segments matching the search, best first.
final searchResultsProvider = FutureProvider<List<Map<String, Object?>>>((
  ref,
) async {
  final query = ftsQuery(ref.watch(searchTextProvider));
  if (query == null) return const [];
  final core = await ref.watch(coreProvider.future);
  ref.listen(coreEventsProvider, (_, next) {
    if (next.value?['type'] == 'transcript.ready') ref.invalidateSelf();
  });
  final got = await core.call('search.query@1', {'q': query, 'limit': 50});
  return (got['hits'] as List<Object?>).cast<Map<String, Object?>>();
});
