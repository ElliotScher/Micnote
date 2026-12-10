// Which AI models this device uses, and whether they're here yet
// (models.list@1), with a button to download each one that isn't
// (model_download.dart: resumed if it stopped, checked against the
// manifest's SHA-256 before the core can use it). The address can still be
// copied, for downloading it some other way into the folder shown.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';
import 'model_downloads.dart';

class ModelsSection extends ConsumerWidget {
  const ModelsSection({super.key});

  static const _jobs = {
    'asr': 'Writing down what you said',
    'vad': 'Finding the speech in a recording',
    'llm': 'Drafting the actions',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final models = ref.watch(modelsProvider);
    return models.when(
      loading: () => const LinearProgressIndicator(),
      error: (e, _) => Text("Couldn't list the models: $e"),
      data: (list) {
        final chosen = list['chosen'] as Map<String, Object?>;
        final all = (list['models'] as List<Object?>)
            .cast<Map<String, Object?>>();
        final device = list['device'] as Map<String, Object?>;
        final dir = list['models_dir'] as String;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Chosen for this ${device['class']} '
              '(${((device['ram_mb'] as int) / 1024).round()} GB of memory'
              '${device['gpu'] == true ? ', with a graphics chip' : ''}):',
            ),
            const SizedBox(height: 8),
            for (final MapEntry(key: kind, value: job) in _jobs.entries)
              _ModelTile(
                job: job,
                model: all
                    .where((m) => m['id'] == chosen[kind])
                    .cast<Map<String, Object?>?>()
                    .firstWhere((_) => true, orElse: () => null),
                dir: dir,
              ),
            const SizedBox(height: 8),
            Text(
              'Model files go in $dir.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    );
  }
}

class _ModelTile extends ConsumerWidget {
  const _ModelTile({required this.job, required this.model, required this.dir});

  final String job;
  final Map<String, Object?>? model;
  final String dir;

  static String _mb(int bytes) => '${(bytes / 1e6).round()} MB';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final m = model;
    if (m == null) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.remove_circle_outline),
        title: Text(job),
        subtitle: const Text(
          'None suits this device yet, so this step is skipped.',
        ),
      );
    }
    final present = m['state'] == 'present';
    final id = m['id'] as String;
    final bytes = m['bytes'] as int;
    final download = ref.watch(modelDownloadsProvider)[id];
    final downloads = ref.read(modelDownloadsProvider.notifier);
    final about = '$id, ${_mb(bytes)}, ${m['license']} licence';
    if (download != null && download.running) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.downloading),
        title: Text(job),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$about: ${_mb(download.have)} of ${_mb(bytes)}'),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: download.total == 0
                  ? null
                  : download.have / download.total,
              semanticsLabel: 'Downloading $id',
            ),
          ],
        ),
        trailing: TextButton(
          onPressed: () => downloads.cancel(id),
          child: const Text('Cancel'),
        ),
      );
    }
    final why = download?.error;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(present ? Icons.check_circle : Icons.download_outlined),
      title: Text(job),
      subtitle: Text(
        '$about: ${present ? 'downloaded' : 'not downloaded yet'}'
        '${why == null ? '' : '. Not downloaded: $why'}',
      ),
      trailing: present
          ? null
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: 'Copy its download address',
                  icon: const Icon(Icons.link),
                  onPressed: () => Clipboard.setData(
                    ClipboardData(text: m['url'] as String),
                  ),
                ),
                IconButton(
                  tooltip: 'Use a copy you already have',
                  icon: const Icon(Icons.folder_open),
                  onPressed: () => downloads.copyFrom(m, dir),
                ),
                FilledButton.tonal(
                  onPressed: () => downloads.start(m, dir),
                  child: Text(why == null ? 'Download' : 'Try again'),
                ),
              ],
            ),
    );
  }
}
