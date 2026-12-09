// The account an event or a task goes in (stage 4 PR 6): the Google and
// Microsoft accounts whose sign-in allows it.
import 'package:flutter/material.dart';

import 'email/accounts.dart';

class AccountPicker extends StatefulWidget {
  const AccountPicker({
    super.key,
    required this.accounts,
    required this.use,
    required this.value,
    required this.onChanged,
  });

  final EmailAccounts accounts;
  final AccountUse use;

  /// The draft's account_id; "" for the default.
  final String value;
  final ValueChanged<String> onChanged;

  @override
  State<AccountPicker> createState() => _AccountPickerState();
}

class _AccountPickerState extends State<AccountPicker> {
  late final Future<List<EmailAccount>> _usable = widget.accounts.usableFor(
    widget.use,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<List<EmailAccount>>(
    future: _usable,
    builder: (context, snap) {
      if (snap.connectionState != ConnectionState.done) {
        return const LinearProgressIndicator();
      }
      final all = snap.data ?? const <EmailAccount>[];
      if (all.isEmpty) {
        return Text(
          'No account allows its ${widget.use.label}: connect a Google or '
          'Microsoft account in Settings, or reconnect one.',
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        );
      }
      final chosen = widget.value.toLowerCase();
      return DropdownButtonFormField<String>(
        initialValue: all.any((a) => a.id == chosen) ? chosen : all.first.id,
        decoration: const InputDecoration(labelText: 'Account'),
        items: [
          for (final a in all)
            DropdownMenuItem(
              value: a.id,
              child: Text(
                a.label.isEmpty ? a.address : '${a.label}: ${a.address}',
              ),
            ),
        ],
        onChanged: (id) => widget.onChanged(id!),
      );
    },
  );
}
