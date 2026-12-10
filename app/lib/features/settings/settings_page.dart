// Settings (stage 4 §3): email accounts, GitHub, AI models, privacy, about.
// Other accounts and vocabulary join it with the connectors that need them.
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:micnote_core/micnote_core.dart';

import '../../router.dart';
import '../../security/lock_ui.dart';
import 'email_accounts_section.dart';
import 'github_section.dart';
import 'models_section.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 8),
      child: Text(text, style: theme.textTheme.titleMedium),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        leading: BackButton(onPressed: () => context.go(Routes.home)),
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        children: [
          heading('Email accounts'),
          const EmailAccountsSection(),
          heading('GitHub'),
          const GitHubSection(),
          heading('AI models'),
          const ModelsSection(),
          heading('Privacy'),
          const Text(
            'Transcription and drafting run on this device; nothing you say '
            'leaves it. Drafting with an online AI (Claude) is built but '
            'switched off: Micnote would only use one through a subscription '
            'you already pay for, and no AI company offers that to apps yet.',
          ),
          const AppLockTile(),
          heading('About'),
          Text(
            'Micnote, with libmicnote ${coreVersion()} (ABI $coreAbiVersion)',
          ),
        ],
      ),
    );
  }
}
