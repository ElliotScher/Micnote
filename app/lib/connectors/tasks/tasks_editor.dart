// The reminder editor (stage 4 §4.7): the account, the title, when it's
// due (or not at all), the list (read from the service; the default one
// unless another is chosen), and notes.
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../account_picker.dart';
import '../email/accounts.dart';
import '../when.dart';
import 'api.dart';
import 'tasks_connector.dart';

class TasksEditor extends StatefulWidget {
  const TasksEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final TasksConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<TasksEditor> createState() => _TasksEditorState();
}

class _TasksEditorState extends State<TasksEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late final _title = TextEditingController(text: '${_p['title'] ?? ''}');
  late final _notes = TextEditingController(text: '${_p['notes'] ?? ''}');
  late Future<List<TaskList>?> _lists = widget.connector.listsFor(
    _p['account_id'] as String?,
  );

  @override
  void dispose() {
    _title.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _set(String key, Object? value) {
    setState(() {
      if (value == null) {
        _p.remove(key);
      } else {
        _p[key] = value;
      }
    });
    widget.onChanged({..._p});
  }

  String? _missing(String key, bool empty) =>
      widget.action.missingFields.contains(key) && empty
      ? 'Still needed'
      : null;

  @override
  Widget build(BuildContext context) {
    final due = parseWhen(_p['due']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AccountPicker(
          accounts: widget.connector.accounts,
          use: AccountUse.tasks,
          value: '${_p['account_id'] ?? ''}',
          onChanged: (id) {
            // Another account has other lists.
            _lists = widget.connector.listsFor(id);
            _p.remove('list');
            _set('account_id', id);
          },
        ),
        TextField(
          controller: _title,
          decoration: InputDecoration(
            labelText: 'Title',
            errorText: _missing('title', _title.text.isEmpty),
          ),
          onChanged: (t) => _set('title', t),
        ),
        WhenField(
          label: 'Due',
          value: due,
          clearable: true,
          error: _missing('due', due == null),
          onChanged: (t) => _set('due', t == null ? null : rfc3339Local(t)),
        ),
        FutureBuilder<List<TaskList>?>(
          future: _lists,
          builder: (context, snap) {
            final lists = snap.data ?? const <TaskList>[];
            // Nothing to choose from: the default list, said plainly.
            if (lists.isEmpty) return const SizedBox.shrink();
            final name = '${_p['list'] ?? ''}';
            final chosen = TasksConnector.listNamed(lists, name) ?? lists.first;
            return DropdownButtonFormField<String>(
              key: ValueKey(chosen.id),
              initialValue: chosen.id,
              decoration: InputDecoration(
                labelText: 'List',
                errorText:
                    name.isNotEmpty &&
                        TasksConnector.listNamed(lists, name) == null
                    ? 'There\'s no list called "$name"'
                    : null,
              ),
              items: [
                for (final l in lists)
                  DropdownMenuItem(value: l.id, child: Text(l.name)),
              ],
              onChanged: (id) {
                final l = lists.firstWhere((l) => l.id == id);
                // The default list is left unnamed in the draft.
                _set('list', l.isDefault ? null : l.name);
              },
            );
          },
        ),
        TextField(
          controller: _notes,
          minLines: 3,
          maxLines: 10,
          decoration: const InputDecoration(
            labelText: 'Notes',
            alignLabelWithHint: true,
          ),
          onChanged: (t) => _set('notes', t),
        ),
      ],
    );
  }
}
