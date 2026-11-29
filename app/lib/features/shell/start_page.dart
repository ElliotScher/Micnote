// What you see while Micnote opens its store, or if it can't.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:micnote_core/micnote_core.dart';

import '../../state/providers.dart';

class StartPage extends ConsumerWidget {
  const StartPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final onboarded = ref.watch(onboardedProvider);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: onboarded.hasError
              ? _Problem(error: onboarded.error!)
              : const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Opening your recordings…'),
                  ],
                ),
        ),
      ),
    );
  }
}

class _Problem extends ConsumerWidget {
  const _Problem({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text("Micnote couldn't start", style: theme.textTheme.headlineSmall),
          const SizedBox(height: 12),
          Text(explain(error)),
          const SizedBox(height: 8),
          SelectableText(
            '$error',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () => ref.invalidate(coreProvider),
            child: const Text('Try again'),
          ),
        ],
      ),
    );
  }

  /// What went wrong, without jargon.
  static String explain(Object error) {
    if (error is CoreException && error.status == CoreStatus.crypto) {
      return "Your recordings are stored encrypted, and the key this "
          "computer has for them doesn't open them. If you restored or moved "
          "Micnote's files, the key may not have come along.";
    }
    if (error is CoreException) {
      return "Micnote's store didn't open. The details below say why.";
    }
    return "Micnote keeps its keys in this computer's secure storage (a "
        "keychain), and couldn't reach it. On Linux that needs a keyring "
        "service such as GNOME Keyring or KWallet to be running.";
  }
}
