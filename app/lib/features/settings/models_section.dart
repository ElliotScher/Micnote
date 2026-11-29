// Which AI models this device uses, and whether they're here yet
// (models.list@1). Downloading them in the app comes with stage 5b; until
// then this says where each file goes.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/providers.dart';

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

class _ModelTile extends StatelessWidget {
  const _ModelTile({required this.job, required this.model, required this.dir});

  final String job;
  final Map<String, Object?>? model;
  final String dir;

  @override
  Widget build(BuildContext context) {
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
    final mb = ((m['bytes'] as int) / 1e6).round();
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(present ? Icons.check_circle : Icons.download_outlined),
      title: Text(job),
      subtitle: Text(
        '${m['id']}, $mb MB, ${m['license']} licence: '
        '${present ? 'downloaded' : 'not downloaded yet'}',
      ),
      trailing: present
          ? null
          : IconButton(
              tooltip: 'Copy its download address',
              icon: const Icon(Icons.link),
              onPressed: () =>
                  Clipboard.setData(ClipboardData(text: m['url'] as String)),
            ),
    );
  }
}
