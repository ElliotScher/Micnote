// The email editor (stage 4 §4.5): the account to send from, recipients as
// chips with suggestions from your contacts, the subject and the body. What
// the planner couldn't fill (a "Jeff" it couldn't place) is marked, and the
// people it might have meant are suggested.
import 'dart:io';

import 'package:flutter/material.dart';

import '../../actions/action.dart';
import 'accounts.dart';
import 'attachments.dart';
import 'contacts.dart';
import 'email_connector.dart';
import 'markdown_preview.dart';

class EmailEditor extends StatefulWidget {
  const EmailEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final EmailConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<EmailEditor> createState() => _EmailEditorState();
}

class _EmailEditorState extends State<EmailEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late final _subject = TextEditingController(text: '${_p['subject'] ?? ''}');
  late final _body = TextEditingController(
    text: '${_p['body_markdown'] ?? ''}',
  );
  bool _preview = false;
  late final Future<List<EmailAccount>> _accounts = widget.connector.accounts
      .list();

  @override
  void dispose() {
    _subject.dispose();
    _body.dispose();
    super.dispose();
  }

  List<String> _list(String key) => [
    for (final e in (_p[key] as List<Object?>? ?? const [])) '$e',
  ];

  void _set(String key, Object? value) {
    setState(() => _p[key] = value);
    widget.onChanged({..._p});
  }

  String _attachError = '';

  Future<void> _attach() async {
    final paths = await widget.connector.pickFiles();
    if (paths.isEmpty) return;
    final have = [
      for (final a in (_p['attachments'] as List<Object?>? ?? const []))
        if (a is Map<String, Object?>) a,
    ];
    try {
      for (final path in paths) {
        if (have.any((a) => a['path'] == path)) continue;
        have.add((await describeFile(path)).toJson());
      }
      _attachError = '';
    } on FileSystemException catch (e) {
      _attachError = "Couldn't attach ${e.path ?? 'it'}: ${e.message}";
    }
    _set('attachments', have);
  }

  String? _missing(String key, bool empty) =>
      widget.action.missingFields.contains(key) && empty
      ? 'Still needed'
      : null;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FutureBuilder<List<EmailAccount>>(
          future: _accounts,
          builder: (context, snap) {
            final all = snap.data ?? const <EmailAccount>[];
            if (snap.connectionState != ConnectionState.done) {
              return const LinearProgressIndicator();
            }
            if (all.isEmpty) {
              return Text(
                'No email account connected: add one in Settings.',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              );
            }
            final chosen = '${_p['account_id'] ?? ''}'.toLowerCase();
            final value = all.any((a) => a.id == chosen)
                ? chosen
                : all.first.id;
            return DropdownButtonFormField<String>(
              initialValue: value,
              decoration: const InputDecoration(labelText: 'From'),
              items: [
                for (final a in all)
                  DropdownMenuItem(
                    value: a.id,
                    child: Text(
                      a.label.isEmpty ? a.address : '${a.label}: ${a.address}',
                    ),
                  ),
              ],
              onChanged: (id) => _set('account_id', id),
            );
          },
        ),
        for (final key in ['to', 'cc', 'bcc'])
          RecipientsField(
            label: key[0].toUpperCase() + key.substring(1),
            values: _list(key),
            error: _missing(key, _list(key).isEmpty),
            search: widget.connector.contacts.search,
            onChanged: (v) => _set(key, v),
          ),
        TextField(
          controller: _subject,
          decoration: InputDecoration(
            labelText: 'Subject',
            errorText: _missing('subject', _subject.text.isEmpty),
          ),
          onChanged: (t) => _set('subject', t),
        ),
        const SizedBox(height: 8),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final f in attachmentsIn(_p))
              InputChip(
                avatar: const Icon(Icons.attach_file, size: 16),
                label: Text('${f.name} (${sizeLabel(f.size)})'),
                onDeleted: () => _set('attachments', [
                  for (final a in attachmentsIn(_p))
                    if (a.path != f.path) a.toJson(),
                ]),
              ),
            TextButton.icon(
              onPressed: _attach,
              icon: const Icon(Icons.attach_file),
              label: const Text('Attach files'),
            ),
          ],
        ),
        if (_attachError.isNotEmpty)
          Text(
            _attachError,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        Align(
          alignment: Alignment.centerRight,
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Write')),
              ButtonSegment(value: true, label: Text('Preview')),
            ],
            selected: {_preview},
            onSelectionChanged: (v) => setState(() => _preview = v.first),
          ),
        ),
        const SizedBox(height: 8),
        if (_preview)
          Container(
            constraints: const BoxConstraints(minHeight: 120),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
              borderRadius: BorderRadius.circular(4),
            ),
            child: MarkdownPreview(_body.text),
          )
        else
          TextField(
            controller: _body,
            minLines: 6,
            maxLines: 16,
            decoration: InputDecoration(
              labelText: 'Message',
              alignLabelWithHint: true,
              helperText: 'Markdown. Your signature is added when it is sent.',
              errorText: _missing('body_markdown', _body.text.isEmpty),
            ),
            onChanged: (t) => _set('body_markdown', t),
          ),
      ],
    );
  }
}

/// Recipients as chips: type a name for suggestions from your contacts, or
/// an address and Enter.
class RecipientsField extends StatefulWidget {
  const RecipientsField({
    super.key,
    required this.label,
    required this.values,
    required this.search,
    required this.onChanged,
    this.error,
  });

  final String label;
  final List<String> values;
  final String? error;
  final Future<List<Contact>> Function(String query) search;
  final ValueChanged<List<String>> onChanged;

  @override
  State<RecipientsField> createState() => _RecipientsFieldState();
}

class _RecipientsFieldState extends State<RecipientsField> {
  String _typoHint = '';

  void _add(String address) {
    final a = address.trim();
    if (a.isEmpty) return;
    if (!isEmailAddress(a)) {
      setState(() => _typoHint = '"$a" isn\'t an email address');
      return;
    }
    setState(() => _typoHint = '');
    if (!widget.values.contains(a)) widget.onChanged([...widget.values, a]);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final v in widget.values)
                InputChip(
                  label: Text(v),
                  onDeleted: () => widget.onChanged([
                    for (final w in widget.values)
                      if (w != v) w,
                  ]),
                ),
            ],
          ),
          Autocomplete<(String, String)>(
            optionsBuilder: (value) async {
              final q = value.text.trim();
              if (q.length < 2) return const [];
              final found = await widget.search(q);
              return [
                for (final c in found)
                  for (final e in c.emails) (c.name, e),
              ];
            },
            displayStringForOption: (o) => o.$2,
            optionsViewBuilder: (context, onSelected, options) => Align(
              alignment: Alignment.topLeft,
              child: Material(
                elevation: 4,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxHeight: 240,
                    maxWidth: 420,
                  ),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final o in options)
                        ListTile(
                          dense: true,
                          title: Text(o.$1),
                          subtitle: Text(o.$2),
                          onTap: () => onSelected(o),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            onSelected: (o) => _add(o.$2),
            fieldViewBuilder: (context, controller, focus, onSubmit) =>
                TextField(
                  controller: controller,
                  focusNode: focus,
                  decoration: InputDecoration(
                    labelText: widget.label,
                    // A typo says more than "still needed".
                    errorText: _typoHint.isNotEmpty ? _typoHint : widget.error,
                  ),
                  onSubmitted: (t) {
                    _add(t);
                    if (_typoHint.isEmpty) controller.clear();
                  },
                ),
          ),
        ],
      ),
    );
  }
}
