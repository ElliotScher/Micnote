// The event editor (stage 4 §4.7): the account, the title, the start and
// end (in this device's zone; moving the start keeps the length), the
// people invited as chips with suggestions from your contacts, where, and
// notes. What the planner couldn't fill is marked.
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../account_picker.dart';
import '../email/accounts.dart';
import '../email/email_editor.dart' show RecipientsField;
import '../when.dart';
import 'calendar_connector.dart';

class CalendarEditor extends StatefulWidget {
  const CalendarEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final CalendarConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<CalendarEditor> createState() => _CalendarEditorState();
}

class _CalendarEditorState extends State<CalendarEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late final _title = TextEditingController(text: '${_p['title'] ?? ''}');
  late final _location = TextEditingController(text: '${_p['location'] ?? ''}');
  late final _notes = TextEditingController(text: '${_p['notes'] ?? ''}');

  @override
  void dispose() {
    _title.dispose();
    _location.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _set(Map<String, Object?> changes) {
    setState(() => _p.addAll(changes));
    widget.onChanged({..._p});
  }

  String? _missing(String key, bool empty) =>
      widget.action.missingFields.contains(key) && empty
      ? 'Still needed'
      : null;

  void _setStart(DateTime? t) {
    final start = parseWhen(_p['start']);
    final end = parseWhen(_p['end']);
    // Keep its length; an hour if there's no end yet.
    final length = start != null && end != null && end.isAfter(start)
        ? end.difference(start)
        : const Duration(hours: 1);
    _set({
      'start': rfc3339Local(t!),
      if (end == null || start != null) 'end': rfc3339Local(t.add(length)),
    });
  }

  @override
  Widget build(BuildContext context) {
    final start = parseWhen(_p['start']);
    final end = parseWhen(_p['end']);
    final attendees = [
      for (final e in (_p['attendees'] as List<Object?>? ?? const [])) '$e',
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AccountPicker(
          accounts: widget.connector.accounts,
          use: AccountUse.calendar,
          value: '${_p['account_id'] ?? ''}',
          onChanged: (id) => _set({'account_id': id}),
        ),
        TextField(
          controller: _title,
          decoration: InputDecoration(
            labelText: 'Title',
            errorText: _missing('title', _title.text.isEmpty),
          ),
          onChanged: (t) => _set({'title': t}),
        ),
        WhenField(
          label: 'Starts',
          value: start,
          error: _missing('start', start == null),
          onChanged: _setStart,
        ),
        WhenField(
          label: 'Ends',
          value: end,
          error: start != null && end != null && !end.isAfter(start)
              ? 'Must be after the start'
              : _missing('end', end == null),
          onChanged: (t) => _set({'end': rfc3339Local(t!)}),
        ),
        RecipientsField(
          label: 'Invite',
          values: attendees,
          error: _missing('attendees', attendees.isEmpty),
          search: widget.connector.contacts.search,
          onChanged: (v) => _set({'attendees': v}),
        ),
        TextField(
          controller: _location,
          decoration: const InputDecoration(
            labelText: 'Where',
            helperText: 'A place, or a video link',
          ),
          onChanged: (t) => _set({'location': t}),
        ),
        TextField(
          controller: _notes,
          minLines: 3,
          maxLines: 10,
          decoration: const InputDecoration(
            labelText: 'Notes',
            alignLabelWithHint: true,
          ),
          onChanged: (t) => _set({'notes': t}),
        ),
      ],
    );
  }
}
