// Email accounts in Settings (stage 4 §4.5): connect Gmail or Outlook (the
// browser opens once, to sign in), add any other by IMAP/SMTP with an app
// password, give each a name and a signature, or remove it. A Gmail or
// Outlook account's sign-in is also its calendar's and tasks' (stage 4
// PR 6): one that doesn't allow them yet says so, with Reconnect.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../connectors/browser_signin.dart';
import '../../connectors/email/accounts.dart';
import '../../connectors/oauth.dart';
import '../../connectors/providers.dart';

/// The accounts, refreshed when one is added or removed.
final emailAccountListProvider = FutureProvider<List<EmailAccount>>((
  ref,
) async {
  final accounts = await ref.watch(emailAccountsProvider.future);
  return accounts.list();
});

/// What each Gmail or Outlook account's sign-in doesn't allow yet, by id.
final missingUsesProvider = FutureProvider<Map<String, List<AccountUse>>>((
  ref,
) async {
  final accounts = await ref.watch(emailAccountsProvider.future);
  return {
    for (final a in await ref.watch(emailAccountListProvider.future))
      a.id: await accounts.missingUses(a),
  };
});

class EmailAccountsSection extends ConsumerWidget {
  const EmailAccountsSection({super.key, this.openBrowser = openSignInPage});

  /// The sign-in opener (tests replace it).
  final OpenBrowser openBrowser;

  Future<void> _connect(
    BuildContext context,
    WidgetRef ref,
    EmailProvider kind,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final accounts = await ref.read(emailAccountsProvider.future);
      messenger.showSnackBar(
        const SnackBar(content: Text('Sign in in your browser…')),
      );
      final a = await accounts.connect(kind, openBrowser);
      ref.invalidate(emailAccountListProvider);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('Connected ${a.address}')));
    } on Object catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _reconnect(
    BuildContext context,
    WidgetRef ref,
    EmailAccount a,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final accounts = await ref.read(emailAccountsProvider.future);
      messenger.showSnackBar(
        SnackBar(content: Text('Sign in as ${a.address} in your browser…')),
      );
      await accounts.reconnect(a, openBrowser);
      ref.invalidate(missingUsesProvider);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('Reconnected ${a.address}')));
    } on Object catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ids = ref.watch(oauthProvidersProvider);
    final list = ref.watch(emailAccountListProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        list.when(
          loading: () => const LinearProgressIndicator(),
          error: (e, _) => Text("Couldn't list them: $e"),
          data: (accounts) => accounts.isEmpty
              ? const Text('No email account connected yet.')
              : Column(
                  children: [
                    for (final a in accounts)
                      Consumer(
                        builder: (context, ref, _) {
                          final missing =
                              ref.watch(missingUsesProvider).value?[a.id] ??
                              const <AccountUse>[];
                          return _row(context, ref, a, missing);
                        },
                      ),
                  ],
                ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: ids.google == null
                  ? null
                  : () => _connect(context, ref, EmailProvider.gmail),
              icon: const Icon(Icons.login),
              label: const Text('Connect Gmail'),
            ),
            OutlinedButton.icon(
              onPressed: ids.microsoft == null
                  ? null
                  : () => _connect(context, ref, EmailProvider.outlook),
              icon: const Icon(Icons.login),
              label: const Text('Connect Outlook'),
            ),
            OutlinedButton.icon(
              onPressed: () => _addImap(context, ref),
              icon: const Icon(Icons.add),
              label: const Text('Other (IMAP/SMTP)'),
            ),
          ],
        ),
        if (ids.google == null || ids.microsoft == null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'This build has no client ID for '
              '${[if (ids.google == null) 'Gmail', if (ids.microsoft == null) 'Outlook'].join(' or ')}, '
              'so it can\'t connect it.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
      ],
    );
  }

  Widget _row(
    BuildContext context,
    WidgetRef ref,
    EmailAccount a,
    List<AccountUse> missing,
  ) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.alternate_email),
    title: Text(a.label.isEmpty ? a.address : a.label),
    subtitle: Text(
      [
        '${a.address} · ${a.provider.name}',
        if (missing.isNotEmpty)
          'Reconnect to allow its ${[for (final u in missing) u.label].join(' and ')}',
      ].join('\n'),
    ),
    trailing: Wrap(
      children: [
        if (missing.isNotEmpty)
          IconButton(
            tooltip: 'Reconnect ${a.address}',
            icon: const Icon(Icons.sync_lock),
            onPressed: () => _reconnect(context, ref, a),
          ),
        IconButton(
          tooltip: 'Edit ${a.address}',
          icon: const Icon(Icons.edit_outlined),
          onPressed: () => _edit(context, ref, a),
        ),
        IconButton(
          tooltip: 'Remove ${a.address}',
          icon: const Icon(Icons.delete_outline),
          onPressed: () async {
            final accounts = await ref.read(emailAccountsProvider.future);
            await accounts.remove(a.id);
            ref.invalidate(emailAccountListProvider);
          },
        ),
      ],
    ),
  );

  Future<void> _edit(
    BuildContext context,
    WidgetRef ref,
    EmailAccount a,
  ) async {
    final edited = await showDialog<EmailAccount>(
      context: context,
      builder: (_) => EditAccountDialog(account: a),
    );
    if (edited == null) return;
    final accounts = await ref.read(emailAccountsProvider.future);
    await accounts.update(edited);
    ref.invalidate(emailAccountListProvider);
  }

  Future<void> _addImap(BuildContext context, WidgetRef ref) async {
    final got = await showDialog<(EmailAccount, String)>(
      context: context,
      builder: (_) => const ImapAccountDialog(),
    );
    if (got == null) return;
    final accounts = await ref.read(emailAccountsProvider.future);
    await accounts.add(got.$1, got.$2);
    ref.invalidate(emailAccountListProvider);
  }
}

/// What it's called, the sender's name, the signature.
class EditAccountDialog extends StatefulWidget {
  const EditAccountDialog({super.key, required this.account});

  final EmailAccount account;

  @override
  State<EditAccountDialog> createState() => _EditAccountDialogState();
}

class _EditAccountDialogState extends State<EditAccountDialog> {
  late final _label = TextEditingController(text: widget.account.label);
  late final _name = TextEditingController(text: widget.account.name);
  late final _signature = TextEditingController(text: widget.account.signature);

  @override
  void dispose() {
    _label.dispose();
    _name.dispose();
    _signature.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.account.address),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _label,
            decoration: const InputDecoration(
              labelText: 'Called',
              helperText: 'What you call it ("work"): "from my work account"',
            ),
          ),
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'Your name'),
          ),
          TextField(
            controller: _signature,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(labelText: 'Signature'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(
          context,
          widget.account.copyWith(
            label: _label.text.trim(),
            name: _name.text.trim(),
            signature: _signature.text,
          ),
        ),
        child: const Text('Save'),
      ),
    ],
  );
}

/// The form for an IMAP/SMTP account. The password is an app password (most
/// providers require one for this), kept in secure storage.
class ImapAccountDialog extends StatefulWidget {
  const ImapAccountDialog({super.key});

  @override
  State<ImapAccountDialog> createState() => _ImapAccountDialogState();
}

class _ImapAccountDialogState extends State<ImapAccountDialog> {
  final _form = GlobalKey<FormState>();
  final _address = TextEditingController();
  final _password = TextEditingController();
  final _username = TextEditingController();
  final _smtpHost = TextEditingController();
  final _smtpPort = TextEditingController(text: '465');
  final _imapHost = TextEditingController();
  final _imapPort = TextEditingController(text: '993');
  MailSecurity _smtpSecurity = MailSecurity.tls;

  @override
  void dispose() {
    for (final c in [
      _address,
      _password,
      _username,
      _smtpHost,
      _smtpPort,
      _imapHost,
      _imapPort,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  /// smtp.example.com and imap.example.com, guessed from the address.
  void _guessServers(String address) {
    final at = address.indexOf('@');
    if (at < 0) return;
    final domain = address.substring(at + 1).trim();
    if (_smtpHost.text.isEmpty || _smtpHost.text.startsWith('smtp.')) {
      _smtpHost.text = 'smtp.$domain';
    }
    if (_imapHost.text.isEmpty || _imapHost.text.startsWith('imap.')) {
      _imapHost.text = 'imap.$domain';
    }
  }

  String? _required(String? v) =>
      v == null || v.trim().isEmpty ? 'Needed' : null;
  String? _port(String? v) {
    final n = int.tryParse(v ?? '');
    return n == null || n <= 0 || n > 65535 ? 'A port, 1-65535' : null;
  }

  void _save() {
    if (!(_form.currentState?.validate() ?? false)) return;
    final account = EmailAccount(
      provider: EmailProvider.imap,
      address: _address.text.trim(),
      label: 'Mail',
      username: _username.text.trim(),
      smtp: MailServer(
        host: _smtpHost.text.trim(),
        port: int.parse(_smtpPort.text),
        security: _smtpSecurity,
      ),
      imap: MailServer(
        host: _imapHost.text.trim(),
        port: int.parse(_imapPort.text),
      ),
    );
    Navigator.pop(context, (account, _password.text));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add an email account'),
      content: SizedBox(
        width: 460,
        child: Form(
          key: _form,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: _address,
                  decoration: const InputDecoration(labelText: 'Address'),
                  validator: (v) =>
                      v != null && v.contains('@') && v.contains('.')
                      ? null
                      : 'An email address',
                  onChanged: _guessServers,
                ),
                TextFormField(
                  controller: _password,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'App password',
                    helperText: 'Made in your provider\'s security settings',
                  ),
                  validator: _required,
                ),
                TextFormField(
                  controller: _username,
                  decoration: const InputDecoration(
                    labelText: 'Login (if not the address)',
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _smtpHost,
                        decoration: const InputDecoration(
                          labelText: 'Sending server (SMTP)',
                        ),
                        validator: _required,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextFormField(
                        controller: _smtpPort,
                        decoration: const InputDecoration(labelText: 'Port'),
                        validator: _port,
                        onChanged: (v) => setState(
                          () => _smtpSecurity = v == '587'
                              ? MailSecurity.starttls
                              : MailSecurity.tls,
                        ),
                      ),
                    ),
                  ],
                ),
                Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: TextFormField(
                        controller: _imapHost,
                        decoration: const InputDecoration(
                          labelText: 'Receiving server (IMAP), for Sent',
                        ),
                        validator: _required,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextFormField(
                        controller: _imapPort,
                        decoration: const InputDecoration(labelText: 'Port'),
                        validator: _port,
                      ),
                    ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _smtpSecurity == MailSecurity.starttls
                        ? 'Port 587: STARTTLS'
                        : 'Encrypted from the start (TLS)',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Add')),
      ],
    );
  }
}
