// The GitHub account in Settings (stage 4 §4.6): connect it (a code is
// shown, and the browser opens once at GitHub's page to type it in), or
// disconnect it.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../connectors/browser_signin.dart';
import '../../connectors/github/auth.dart';
import '../../connectors/oauth.dart';
import '../../connectors/providers.dart';

/// The connected login, refreshed when it changes.
final githubLoginProvider = FutureProvider<String?>((ref) async {
  final account = await ref.watch(githubAccountProvider.future);
  return account.login();
});

class GitHubSection extends ConsumerWidget {
  const GitHubSection({super.key, this.openBrowser = openSignInPage});

  /// The sign-in opener (tests replace it).
  final OpenBrowser openBrowser;

  Future<void> _connect(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    // Loaded: the section is showing what it said.
    final account = ref.read(githubAccountProvider).requireValue;
    final login = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ConnectDialog(account: account, open: openBrowser),
    );
    ref.invalidate(githubLoginProvider);
    if (login != null) {
      messenger.showSnackBar(SnackBar(content: Text('Connected $login')));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final configured = ref.watch(githubDeviceFlowProvider) != null;
    return ref
        .watch(githubLoginProvider)
        .when(
          loading: () => const LinearProgressIndicator(),
          error: (e, _) => Text("Couldn't check it: $e"),
          data: (login) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (login != null)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.code),
                  title: Text(login),
                  subtitle: const Text(
                    'Issues, comments and reviews are made as this account.',
                  ),
                  trailing: IconButton(
                    tooltip: 'Disconnect $login',
                    icon: const Icon(Icons.link_off),
                    onPressed: () async {
                      final account = await ref.read(
                        githubAccountProvider.future,
                      );
                      await account.disconnect();
                      ref.invalidate(githubLoginProvider);
                    },
                  ),
                )
              else
                const Text('No GitHub account connected yet.'),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: configured ? () => _connect(context, ref) : null,
                icon: const Icon(Icons.login),
                label: Text(
                  login == null ? 'Connect GitHub' : 'Connect another account',
                ),
              ),
              if (!configured)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    "GitHub isn't set up in this build (it has no client ID).",
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              if (login != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    'Disconnecting forgets the account here. To revoke '
                    "Micnote's access too, remove it under GitHub's "
                    'Settings › Applications.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        );
  }
}

/// Shows the code to type at GitHub, and closes with the login once the
/// user has said yes (null if cancelled or it failed).
class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog({required this.account, required this.open});

  final GitHubAccount account;
  final OpenBrowser open;

  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  DeviceCode? _code;
  String _error = '';
  bool _cancelled = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    try {
      final login = await widget.account.connect(
        (code) {
          if (mounted) setState(() => _code = code);
        },
        widget.open,
        stopped: () => _cancelled,
      );
      if (mounted) Navigator.of(context).pop(login);
    } on Object catch (e) {
      if (_cancelled || !mounted) return;
      setState(() => _error = e is OAuthFailed ? e.message : '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final code = _code;
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('Connect GitHub'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_error.isNotEmpty)
              Text(_error, style: TextStyle(color: theme.colorScheme.error))
            else if (code == null)
              const LinearProgressIndicator()
            else ...[
              Text(
                'Your browser has opened GitHub. Type this code there, '
                'then come back:',
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  SelectableText(
                    code.userCode,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontFamily: 'monospace',
                    ),
                  ),
                  IconButton(
                    tooltip: 'Copy the code',
                    icon: const Icon(Icons.copy),
                    onPressed: () =>
                        Clipboard.setData(ClipboardData(text: code.userCode)),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                'If it didn\'t open, go to ${code.verificationUri}.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            _cancelled = true;
            Navigator.of(context).pop();
          },
          child: Text(_error.isEmpty ? 'Cancel' : 'Close'),
        ),
      ],
    );
  }
}
