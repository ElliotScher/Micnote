// The downloads in progress, by model id, for the models section: how far
// each has got, and why one stopped. One at a time per model; a finished one
// refreshes models.list@1, whose `state` then says "present".
import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../connectors/providers.dart';
import '../../state/providers.dart';
import 'model_download.dart';

class ModelDownloadState {
  const ModelDownloadState({
    this.have = 0,
    this.total = 0,
    this.running = false,
    this.error,
  });

  final int have;
  final int total;
  final bool running;
  final String? error;
}

/// Makes the downloader for a models folder; a test swaps it.
final modelDownloaderProvider = Provider<ModelDownloader Function(String dir)>(
  (ref) =>
      (dir) => ModelDownloader(ref.watch(httpClientProvider), dir),
);

/// Asks the user for a model file they already have; a test swaps it.
final modelFilePickerProvider = Provider<Future<String?> Function()>(
  (ref) =>
      () async => (await fs.openFile())?.path,
);

final modelDownloadsProvider =
    NotifierProvider<ModelDownloads, Map<String, ModelDownloadState>>(
      ModelDownloads.new,
    );

class ModelDownloads extends Notifier<Map<String, ModelDownloadState>> {
  final _cancelled = <String>{};

  @override
  Map<String, ModelDownloadState> build() => const {};

  void _set(String id, ModelDownloadState s) => state = {...state, id: s};

  /// Downloads (or resumes) [model], one of models.list@1's, into [dir].
  Future<void> start(Map<String, Object?> model, String dir) =>
      _run(model, dir, (d, m, progress, cancelled) {
        return d.download(m, onProgress: progress, cancelled: cancelled);
      });

  /// Asks for a file the user already has, and copies it into [dir] if it
  /// is [model]. Nothing happens if they pick none.
  Future<void> copyFrom(Map<String, Object?> model, String dir) async {
    final path = await ref.read(modelFilePickerProvider)();
    if (path == null) return;
    await _run(model, dir, (d, m, progress, cancelled) {
      return d.copyFrom(m, path, onProgress: progress, cancelled: cancelled);
    });
  }

  Future<void> _run(
    Map<String, Object?> model,
    String dir,
    Future<bool> Function(
      ModelDownloader d,
      ModelFile m,
      void Function(int, int) progress,
      bool Function() cancelled,
    )
    fetch,
  ) async {
    final m = ModelFile.fromJson(model);
    if (state[m.id]?.running ?? false) return;
    _cancelled.remove(m.id);
    _set(m.id, ModelDownloadState(total: m.bytes, running: true));
    final downloader = ref.read(modelDownloaderProvider)(dir);
    try {
      final done = await fetch(
        downloader,
        m,
        (have, total) => _set(
          m.id,
          ModelDownloadState(have: have, total: total, running: true),
        ),
        () => _cancelled.contains(m.id),
      );
      state = {...state}..remove(m.id);
      if (done) ref.invalidate(modelsProvider);
    } on DownloadError catch (e) {
      _set(m.id, ModelDownloadState(total: m.bytes, error: e.message));
    }
  }

  /// Stops it after the piece arriving now; what's here is kept.
  void cancel(String id) => _cancelled.add(id);
}
