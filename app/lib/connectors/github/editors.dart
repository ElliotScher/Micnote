// The issue and comment editors (stage 4 §4.6), and the fields they share
// with the review editor: the repository (your recent ones suggested), and
// markdown with Write and Preview. What the planner couldn't fill is
// marked.
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../email/markdown_preview.dart';
import 'github_connector.dart';

String? stillNeeded(ActionView a, String key, bool empty) =>
    a.missingFields.contains(key) && empty ? 'Still needed' : null;

/// The repository, as owner/name, with your recent ones suggested.
class RepoField extends StatelessWidget {
  const RepoField({
    super.key,
    required this.initial,
    required this.repos,
    required this.onChanged,
    this.error,
  });

  final String initial;
  final Future<List<String>> Function() repos;
  final ValueChanged<String> onChanged;
  final String? error;

  @override
  Widget build(BuildContext context) => Autocomplete<String>(
    initialValue: TextEditingValue(text: initial),
    optionsBuilder: (value) async {
      final q = value.text.trim().toLowerCase();
      try {
        return [
          for (final r in await repos())
            if (r.toLowerCase().contains(q)) r,
        ].take(8);
      } on Object {
        return const [];
      }
    },
    onSelected: onChanged,
    fieldViewBuilder: (context, controller, focus, _) => TextField(
      controller: controller,
      focusNode: focus,
      decoration: InputDecoration(
        labelText: 'Repository',
        hintText: 'owner/name',
        errorText: error,
      ),
      onChanged: (t) => onChanged(t.trim()),
    ),
  );
}

/// Markdown, with a toggle to see it rendered.
class MarkdownField extends StatefulWidget {
  const MarkdownField({
    super.key,
    required this.label,
    required this.initial,
    required this.onChanged,
    this.error,
    this.minLines = 6,
  });

  final String label;
  final String initial;
  final ValueChanged<String> onChanged;
  final String? error;
  final int minLines;

  @override
  State<MarkdownField> createState() => _MarkdownFieldState();
}

class _MarkdownFieldState extends State<MarkdownField> {
  late final _text = TextEditingController(text: widget.initial);
  bool _preview = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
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
          constraints: const BoxConstraints(minHeight: 80),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
            borderRadius: BorderRadius.circular(4),
          ),
          child: MarkdownPreview(_text.text),
        )
      else
        TextField(
          controller: _text,
          minLines: widget.minLines,
          maxLines: widget.minLines + 10,
          decoration: InputDecoration(
            labelText: widget.label,
            alignLabelWithHint: true,
            helperText: 'Markdown',
            errorText: widget.error,
          ),
          onChanged: widget.onChanged,
        ),
    ],
  );
}

/// Choices as chips (labels, assignees): the repository's, and any the
/// draft already has.
class ChoiceChips extends StatelessWidget {
  const ChoiceChips({
    super.key,
    required this.label,
    required this.options,
    required this.chosen,
    required this.onChanged,
  });

  final String label;
  final List<String> options;
  final List<String> chosen;
  final ValueChanged<List<String>> onChanged;

  @override
  Widget build(BuildContext context) {
    final all = {...chosen, ...options}.toList();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: Theme.of(context).textTheme.labelLarge),
          if (all.isEmpty)
            Text('None here.', style: Theme.of(context).textTheme.bodySmall),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final o in all)
                FilterChip(
                  label: Text(o),
                  selected: chosen.contains(o),
                  onSelected: (on) => onChanged([
                    for (final c in all)
                      if (c == o ? on : chosen.contains(c)) c,
                  ]),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// What a repository offers an issue.
typedef RepoChoices = ({
  List<String> labels,
  List<String> assignees,
  List<(int, String)> milestones,
});

class IssueEditor extends StatefulWidget {
  const IssueEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final GitHubConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<IssueEditor> createState() => _IssueEditorState();
}

class _IssueEditorState extends State<IssueEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late final _title = TextEditingController(text: '${_p['title'] ?? ''}');
  late Future<RepoChoices?> _choices = _load('${_p['repo'] ?? ''}');

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<RepoChoices?> _load(String repo) async {
    if (!isRepoName(repo)) return null;
    final api = widget.connector.api;
    try {
      return (
        labels: await api.labels(repo),
        assignees: await api.assignees(repo),
        milestones: await api.milestones(repo),
      );
    } on Object {
      return null;
    }
  }

  void _set(String key, Object? value) {
    setState(() => _p[key] = value);
    widget.onChanged({..._p});
  }

  List<String> _list(String key) => [
    for (final e in (_p[key] as List<Object?>? ?? const [])) '$e',
  ];

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RepoField(
          initial: '${_p['repo'] ?? ''}',
          repos: widget.connector.repoNames,
          error: stillNeeded(a, 'repo', '${_p['repo'] ?? ''}'.isEmpty),
          onChanged: (r) {
            _set('repo', r);
            setState(() {
              _choices = _load(r);
            });
          },
        ),
        TextField(
          controller: _title,
          decoration: InputDecoration(
            labelText: 'Title',
            errorText: stillNeeded(a, 'title', _title.text.isEmpty),
          ),
          onChanged: (t) => _set('title', t),
        ),
        const SizedBox(height: 8),
        MarkdownField(
          label: 'Description',
          initial: '${_p['body_markdown'] ?? ''}',
          onChanged: (t) => _set('body_markdown', t),
        ),
        FutureBuilder<RepoChoices?>(
          future: _choices,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.only(top: 12),
                child: LinearProgressIndicator(),
              );
            }
            final c = snap.data;
            final milestone = _p['milestone'] as int?;
            final milestones = c?.milestones ?? const [];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (c == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      "The repository's labels and people aren't available "
                      'now; you can still file it.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ChoiceChips(
                  label: 'Labels',
                  options: c?.labels ?? const [],
                  chosen: _list('labels'),
                  onChanged: (v) => _set('labels', v),
                ),
                ChoiceChips(
                  label: 'Assignees',
                  options: c?.assignees ?? const [],
                  chosen: _list('assignees'),
                  onChanged: (v) => _set('assignees', v),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<int?>(
                  initialValue: milestones.any((m) => m.$1 == milestone)
                      ? milestone
                      : null,
                  decoration: const InputDecoration(labelText: 'Milestone'),
                  items: [
                    const DropdownMenuItem(value: null, child: Text('None')),
                    for (final (n, title) in milestones)
                      DropdownMenuItem(value: n, child: Text(title)),
                  ],
                  onChanged: (m) => _set('milestone', m),
                ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class CommentEditor extends StatefulWidget {
  const CommentEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final GitHubConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<CommentEditor> createState() => _CommentEditorState();
}

class _CommentEditorState extends State<CommentEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late final _number = TextEditingController(text: '${_p['number'] ?? ''}');

  @override
  void dispose() {
    _number.dispose();
    super.dispose();
  }

  void _set(String key, Object? value) {
    setState(() => _p[key] = value);
    widget.onChanged({..._p});
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.action;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RepoField(
          initial: '${_p['repo'] ?? ''}',
          repos: widget.connector.repoNames,
          error: stillNeeded(a, 'repo', '${_p['repo'] ?? ''}'.isEmpty),
          onChanged: (r) => _set('repo', r),
        ),
        TextField(
          controller: _number,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: 'Issue or pull request number',
            prefixText: '#',
            errorText: stillNeeded(a, 'number', _number.text.isEmpty),
          ),
          onChanged: (t) => _set('number', int.tryParse(t.trim())),
        ),
        const SizedBox(height: 8),
        MarkdownField(
          label: 'Comment',
          initial: '${_p['body_markdown'] ?? ''}',
          error: stillNeeded(
            a,
            'body_markdown',
            '${_p['body_markdown'] ?? ''}'.isEmpty,
          ),
          onChanged: (t) => _set('body_markdown', t),
        ),
      ],
    );
  }
}
