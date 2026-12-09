// Editing an action's draft (stage 4 §4.2): every change is saved as a new
// revision, the user's, a moment after typing stops, and any unsaved
// change when it closes. The connector's own editor if it has one (PRs 4-5);
// until then, a plain field per parameter.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:micnote_core/micnote_core.dart';

import 'action.dart';
import 'connector.dart';
import 'providers.dart';

/// Opens the editor; returns the action as last saved.
Future<ActionView?> showActionEditor(
  BuildContext context,
  ActionView action,
  ActionTools tools, {
  Duration debounce = const Duration(milliseconds: 800),
}) => showDialog<ActionView>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      ActionEditor(action: action, tools: tools, debounce: debounce),
);

class ActionEditor extends StatefulWidget {
  const ActionEditor({
    super.key,
    required this.action,
    required this.tools,
    this.debounce = const Duration(milliseconds: 800),
  });

  final ActionView action;
  final ActionTools tools;
  final Duration debounce;

  @override
  State<ActionEditor> createState() => _ActionEditorState();
}

class _ActionEditorState extends State<ActionEditor> {
  late ActionView _saved = widget.action;
  late Map<String, Object?> _params = {...widget.action.params};
  Timer? _timer;
  bool _dirty = false;
  Future<void>? _saving;
  String _status = '';

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _changed(Map<String, Object?> params) {
    _params = params;
    _dirty = true;
    _timer?.cancel();
    _timer = Timer(widget.debounce, () => unawaited(_save()));
    setState(() => _status = 'Editing…');
  }

  Future<void> _save() async {
    // One save at a time, each from the revision the last one made.
    await _saving;
    if (!_dirty) return;
    _dirty = false;
    final saving = () async {
      try {
        _saved = await widget.tools.moves.edit(_saved, _params);
        if (mounted) setState(() => _status = 'Saved');
      } on CoreException catch (e) {
        _dirty = true;
        if (mounted) setState(() => _status = "Couldn't save: ${e.message}");
      }
    }();
    _saving = saving;
    await saving;
  }

  /// Asks the planner to redo the draft ("shorter"): a new revision comes
  /// back as its own, so the editor closes and the card shows it.
  Future<void> _rewrite(String instruction) async {
    _timer?.cancel();
    await _save();
    try {
      await widget.tools.moves.core.submit('planner.redraft@1', {
        'action': _saved.id,
        'instruction': instruction,
      });
      if (mounted) Navigator.of(context).pop(_saved);
    } on CoreException catch (e) {
      if (mounted) setState(() => _status = "Couldn't rewrite: ${e.message}");
    }
  }

  Future<void> _close() async {
    _timer?.cancel();
    await _save();
    if (mounted) Navigator.of(context).pop(_saved);
  }

  @override
  Widget build(BuildContext context) {
    final connector = widget.tools.registry[_saved.connector];
    final custom = connector?.editor(_saved, _changed);
    final screen = MediaQuery.sizeOf(context);
    return AlertDialog(
      title: Text('${_saved.connector} · ${_saved.type}'),
      content: custom is WideEditor
          ? SizedBox(
              width: math.min(1200, screen.width * 0.9),
              height: math.min(720, screen.height * 0.7),
              child: custom,
            )
          : SizedBox(
              width: 520,
              child: SingleChildScrollView(
                child:
                    custom ??
                    PlainParamsEditor(
                      params: _params,
                      missing: _saved.missingFields,
                      onChanged: _changed,
                    ),
              ),
            ),
      actions: [
        for (final (label, instruction) in const [
          ('Shorter', 'Make it shorter.'),
          ('More formal', 'Make it more formal.'),
          ('Friendlier', 'Make it friendlier.'),
        ])
          ActionChip(
            avatar: const Icon(Icons.auto_awesome, size: 16),
            label: Text(label),
            onPressed: () => _rewrite(instruction),
          ),
        Text(_status, style: Theme.of(context).textTheme.bodySmall),
        FilledButton(onPressed: _close, child: const Text('Done')),
      ],
    );
  }
}

/// One text field per parameter: text as typed, a list one item per line.
/// Other values (numbers, objects) are shown, not edited, until each
/// action type has its own editor.
class PlainParamsEditor extends StatefulWidget {
  const PlainParamsEditor({
    super.key,
    required this.params,
    required this.missing,
    required this.onChanged,
  });

  final Map<String, Object?> params;
  final List<String> missing;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<PlainParamsEditor> createState() => _PlainParamsEditorState();
}

class _PlainParamsEditorState extends State<PlainParamsEditor> {
  late final Map<String, Object?> _values = {...widget.params};
  late final Map<String, TextEditingController> _text = {
    for (final key in {...widget.params.keys, ...widget.missing})
      if (_editable(widget.params[key]))
        key: TextEditingController(text: _show(widget.params[key])),
  };

  static bool _editable(Object? v) =>
      v == null || v is String || (v is List && v.every((e) => e is String));

  static String _show(Object? v) => switch (v) {
    final List<Object?> l => l.join('\n'),
    null => '',
    _ => '$v',
  };

  @override
  void dispose() {
    for (final c in _text.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _set(String key, String text) {
    final before = widget.params[key];
    _values[key] = before is List
        ? text
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .toList()
        : text;
    widget.onChanged({..._values});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final MapEntry(:key, :value) in _text.entries)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(
              controller: value,
              minLines: 1,
              maxLines: key.startsWith('body') || widget.params[key] is List
                  ? 8
                  : 1,
              decoration: InputDecoration(
                labelText: key,
                errorText: widget.missing.contains(key) && value.text.isEmpty
                    ? 'Still needed'
                    : null,
                helperText: widget.params[key] is List ? 'One per line' : null,
              ),
              onChanged: (t) => _set(key, t),
            ),
          ),
        for (final MapEntry(:key, :value) in widget.params.entries)
          if (!_text.containsKey(key))
            Text('$key: $value', style: theme.textTheme.bodySmall),
      ],
    );
  }
}
