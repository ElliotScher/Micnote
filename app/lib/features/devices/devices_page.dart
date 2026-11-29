// The pucks paired with this computer (stage 4 PR 2's status screen): when
// each was last seen, its firmware, and syncing one now.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:micnote_core/micnote_core.dart';

import '../../router.dart';
import '../../state/providers.dart';
import 'pair_dialog.dart';
import 'usb_ports.dart';

class DevicesPage extends ConsumerWidget {
  const DevicesPage({super.key, this.ports});

  /// The ports to offer; found on this computer when null (tests set it).
  final List<String>? ports;

  Future<void> _sync(BuildContext context, WidgetRef ref) async {
    final found = ports ?? likelyUsbPorts();
    final messenger = ScaffoldMessenger.of(context);
    if (found.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: Text('No puck found: is it plugged in?')),
      );
      return;
    }
    try {
      final core = await ref.read(coreProvider.future);
      await core.submit('sync.run@1', {'usb': found.first});
      messenger.showSnackBar(const SnackBar(content: Text('Syncing…')));
    } on CoreException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devices = ref.watch(devicesProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pucks'),
        leading: BackButton(onPressed: () => context.go(Routes.home)),
        actions: [
          IconButton(
            tooltip: 'Sync now',
            icon: const Icon(Icons.sync),
            onPressed: () => _sync(context, ref),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => showPairDialog(context, ports: ports),
        icon: const Icon(Icons.add_link),
        label: const Text('Pair a puck'),
      ),
      body: devices.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text("Couldn't list the pucks: $e")),
        data: (list) => list.isEmpty
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'No puck paired yet. Pair one to start syncing its '
                    'recordings.',
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : ListView(
                children: [
                  for (final d in list)
                    ListTile(
                      leading: const Icon(Icons.radio_button_checked),
                      title: Text('${d['name']}'),
                      subtitle: Text(_describe(d)),
                    ),
                ],
              ),
      ),
    );
  }

  static String _describe(Map<String, Object?> d) {
    final seen = d['last_seen'] as int?;
    final fw = d['fw_version'] as String? ?? '';
    return [
      seen == null
          ? 'Not synced yet'
          : 'Last synced ${DateTime.fromMillisecondsSinceEpoch(seen).toLocal().toString().substring(0, 16)}',
      if (fw.isNotEmpty) 'firmware $fw',
      'ID ${d['device_id']}',
    ].join(' · ');
  }
}
