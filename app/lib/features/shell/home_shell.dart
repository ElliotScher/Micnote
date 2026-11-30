// The main window (stage 4 §4.1): three panes when there's room
// (recordings / what was said / actions), two on a narrower window, one on
// a phone-sized one.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../router.dart';
import '../../state/providers.dart';
import '../inbox/inbox_panes.dart';

class HomeShell extends ConsumerWidget {
  const HomeShell({super.key});

  static const wide = 1100.0;
  static const medium = 700.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(selectedRecordingProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Micnote'),
        leading: selected != null && MediaQuery.sizeOf(context).width < medium
            ? BackButton(
                onPressed: () =>
                    ref.read(selectedRecordingProvider.notifier).select(null),
              )
            : null,
        actions: [
          IconButton(
            tooltip: 'Actions',
            icon: const Icon(Icons.checklist),
            onPressed: () => context.go(Routes.actions),
          ),
          IconButton(
            tooltip: 'Pucks',
            icon: const Icon(Icons.radio_button_checked),
            onPressed: () => context.go(Routes.devices),
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => context.go(Routes.settings),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, box) {
          const divider = VerticalDivider(width: 1);
          if (box.maxWidth >= wide) {
            return const Row(
              children: [
                SizedBox(width: 320, child: RecordingList()),
                divider,
                Expanded(flex: 3, child: TranscriptPane()),
                divider,
                Expanded(flex: 2, child: ActionsPane()),
              ],
            );
          }
          if (box.maxWidth >= medium) {
            return const Row(
              children: [
                SizedBox(width: 280, child: RecordingList()),
                divider,
                Expanded(
                  child: Column(
                    children: [
                      Expanded(flex: 3, child: TranscriptPane()),
                      Divider(height: 1),
                      Expanded(flex: 2, child: ActionsPane()),
                    ],
                  ),
                ),
              ],
            );
          }
          return selected == null
              ? const RecordingList()
              : const Column(
                  children: [
                    Expanded(flex: 3, child: TranscriptPane()),
                    Divider(height: 1),
                    Expanded(flex: 2, child: ActionsPane()),
                  ],
                );
        },
      ),
    );
  }
}
