// The pull request review editor (stage 4 §4.6): the verdict and summary,
// the changed files, and each file's diff with the review's comments on
// their lines. Tap a line to comment on it. A comment can be edited,
// deleted, made into a suggested change, or moved to another line.
//
// The diff shown is the one kept with the item, which the core checks the
// comments against at confirm. If the pull request has changed since (new
// commits), the editor says so and offers to move the comments onto the
// new diff (reanchor.dart); those it can't place are listed, to move or
// delete.
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../actions/action.dart';
import '../../../actions/connector.dart';
import '../editors.dart';
import '../github_connector.dart';
import 'diff_parse.dart';
import 'diff_view.dart';
import 'reanchor.dart';

class PrReviewEditor extends StatefulWidget implements WideEditor {
  const PrReviewEditor({
    super.key,
    required this.action,
    required this.connector,
    required this.onChanged,
  });

  final ActionView action;
  final GitHubConnector connector;
  final ValueChanged<Map<String, Object?>> onChanged;

  @override
  State<PrReviewEditor> createState() => _PrReviewEditorState();
}

/// Whether two lookups of a pull request are of the same commit (by its
/// SHA, or, for one the CLI made without it, by the diff).
bool sameVersion(Map<String, Object?> a, Map<String, Object?> b) {
  final x = '${a['head_sha'] ?? ''}';
  final y = '${b['head_sha'] ?? ''}';
  if (x.isNotEmpty && y.isNotEmpty) return x == y;
  return jsonEncode(a['files']) == jsonEncode(b['files']);
}

class _PrReviewEditorState extends State<PrReviewEditor> {
  late final Map<String, Object?> _p = {...widget.action.params};
  late List<Map<String, Object?>> _comments = [
    for (final c in GitHubConnector.commentsOf(_p)) {...c},
  ];
  Map<String, Object?>? _anchored;
  Map<String, Object?>? _live;
  bool _loading = true;
  String _note = '';
  int _file = 0;
  int? _moving;

  GitHubConnector get _c => widget.connector;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final a = widget.action;
    Map<String, Object?>? anchored;
    Map<String, Object?>? live;
    var note = '';
    try {
      anchored = await _c.anchoredPr(a);
    } on Object {
      anchored = null;
    }
    final repo = '${_p['repo'] ?? ''}';
    final number = _p['number'];
    if (anchored != null &&
        (anchored['repo'] != repo || anchored['number'] != number)) {
      anchored = null; // another pull request's
    }
    if (isRepoName(repo) && number is int) {
      try {
        live = await _c.api.pullRequest(repo, number);
      } on Object catch (e) {
        note = "Couldn't get the pull request from GitHub: $e";
      }
    }
    // None kept yet, or the same version with less said about it: keep
    // GitHub's as it is now.
    if (live != null && (anchored == null || sameVersion(anchored, live))) {
      try {
        await _c.anchor(a, live);
        anchored = live;
      } on Object catch (e) {
        note = "Couldn't keep the pull request with the draft: $e";
      }
    }
    if (!mounted) return;
    setState(() {
      _anchored = anchored;
      _live = live;
      _note = note;
      _loading = false;
    });
  }

  void _save() {
    _p['comments'] = [
      for (final c in _comments) {...c},
    ];
    widget.onChanged({..._p});
  }

  void _set(String key, Object? value) {
    setState(() => _p[key] = value);
    widget.onChanged({..._p});
  }

  bool get _moved =>
      _anchored != null && _live != null && !sameVersion(_anchored!, _live!);

  Future<void> _reanchor() async {
    final live = _live!;
    final r = reanchor(_comments, filesOf(_anchored), filesOf(live));
    try {
      await _c.anchor(widget.action, live);
    } on Object catch (e) {
      setState(() => _note = "Couldn't move to the new version: $e");
      return;
    }
    setState(() {
      _anchored = live;
      _comments = r.comments;
      _note = r.flagged.isEmpty
          ? 'Moved to the new version.'
          : 'Moved to the new version; ${r.flagged.length} comment'
                "${r.flagged.length == 1 ? '' : 's'} couldn't be placed: "
                'move or delete ${r.flagged.length == 1 ? 'it' : 'them'}.';
      _file = 0;
    });
    _save();
  }

  void _tapLine(DiffFile file, DiffRow row) {
    final moving = _moving;
    setState(() {
      if (moving != null) {
        final c = _comments[moving];
        final keep = sideNamed(c['side']);
        final side = keep != null && row.lineOn(keep) != null
            ? keep
            : row.defaultSide!;
        _comments[moving] = {
          ...c,
          'path': file.path,
          'side': sideName(side),
          'line': row.lineOn(side),
        };
        _moving = null;
      } else {
        final side = row.defaultSide!;
        _comments.add({
          'path': file.path,
          'line': row.lineOn(side),
          'side': sideName(side),
          'body_markdown': '',
        });
      }
    });
    _save();
  }

  void _delete(int i) {
    setState(() {
      _comments.removeAt(i);
      _moving = null;
    });
    _save();
  }

  // In place: the card is keyed by its comment, and keeps its focus.
  void _edit(int i, String body) {
    _comments[i]['body_markdown'] = body;
    _save();
  }

  /// The comments that aren't on a line of `files`.
  List<int> _offDiff(List<DiffFile> files) {
    final out = <int>[];
    for (final (i, c) in _comments.indexed) {
      final side = sideNamed(c['side']);
      final line = c['line'];
      if (side == null ||
          line is! int ||
          !onDiff(files, '${c['path']}', side, line)) {
        out.add(i);
      }
    }
    return out;
  }

  Widget _card(int i, DiffRow? row) => _CommentCard(
    key: ObjectKey(_comments[i]),
    comment: _comments[i],
    row: row,
    moving: _moving == i,
    onChanged: (body) => _edit(i, body),
    onDelete: () => _delete(i),
    onMove: () => setState(() => _moving = _moving == i ? null : i),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final a = widget.action;
    final files = filesOf(_anchored);
    final verdict = '${_p['verdict'] ?? 'COMMENT'}';
    final off = _loading ? const <int>[] : _offDiff(files);
    final file = files.isEmpty ? null : files[_file.clamp(0, files.length - 1)];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                [
                  '${_p['repo'] ?? '?'}#${_p['number'] ?? '?'}',
                  if (_anchored?['title'] case final String t when t.isNotEmpty)
                    t,
                ].join(' · '),
                style: theme.textTheme.titleSmall,
              ),
            ),
            SegmentedButton<String>(
              segments: [
                for (final MapEntry(:key, :value) in verdictLabels.entries)
                  ButtonSegment(value: key, label: Text(value)),
              ],
              selected: {verdict},
              onSelectionChanged: (v) => _set('verdict', v.first),
            ),
          ],
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_moved)
          MaterialBanner(
            content: const Text(
              'This pull request has changed since the review was drafted. '
              'The comments are on the old version.',
            ),
            actions: [
              TextButton(
                onPressed: _reanchor,
                child: const Text('Move them to the new version'),
              ),
            ],
          ),
        if (_note.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(_note, style: theme.textTheme.bodySmall),
          ),
        SizedBox(
          height: 150,
          child: SingleChildScrollView(
            child: MarkdownField(
              label: 'Summary',
              initial: '${_p['summary_markdown'] ?? ''}',
              minLines: 3,
              error: stillNeeded(
                a,
                'summary_markdown',
                '${_p['summary_markdown'] ?? ''}'.isEmpty,
              ),
              onChanged: (t) => _set('summary_markdown', t),
            ),
          ),
        ),
        if (off.isNotEmpty) ...[
          Text(
            'Not on a line of the diff: move or delete these.',
            style: TextStyle(color: theme.colorScheme.error),
          ),
          for (final i in off) _card(i, null),
        ],
        if (_moving != null)
          Text(
            'Tap the line to move the comment to.',
            style: TextStyle(color: theme.colorScheme.primary),
          ),
        const Divider(),
        Expanded(
          child: file == null
              ? Center(
                  child: Text(
                    _loading
                        ? 'Loading the pull request…'
                        : 'No diff to show: check the repository and number.',
                  ),
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: 240,
                      child: ListView(
                        children: [
                          for (final (i, f) in files.indexed)
                            ListTile(
                              dense: true,
                              selected: f == file,
                              title: Text(
                                f.path,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(f.status),
                              trailing: switch (_comments
                                  .where((c) => c['path'] == f.path)
                                  .length) {
                                0 => null,
                                final n => Badge(label: Text('$n')),
                              },
                              onTap: () => setState(() => _file = i),
                            ),
                        ],
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: DiffView(
                        key: ValueKey(file.path),
                        file: file,
                        comments: _comments,
                        moving: _moving != null,
                        onTapLine: (row) => _tapLine(file, row),
                        card: _card,
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}

class _CommentCard extends StatefulWidget {
  const _CommentCard({
    super.key,
    required this.comment,
    required this.row,
    required this.moving,
    required this.onChanged,
    required this.onDelete,
    required this.onMove,
  });

  final Map<String, Object?> comment;

  /// The line it's on; null if it isn't on the diff.
  final DiffRow? row;
  final bool moving;
  final ValueChanged<String> onChanged;
  final VoidCallback onDelete;
  final VoidCallback onMove;

  @override
  State<_CommentCard> createState() => _CommentCardState();
}

class _CommentCardState extends State<_CommentCard> {
  late final _body = TextEditingController(
    text: '${widget.comment['body_markdown'] ?? ''}',
  );

  @override
  void dispose() {
    _body.dispose();
    super.dispose();
  }

  /// GitHub's suggested change: the line as it is, to edit into what it
  /// should be.
  void _suggest() {
    final lead = _body.text.trimRight();
    _body.text =
        '${lead.isEmpty ? '' : '$lead\n\n'}```suggestion\n${widget.row!.text}\n```';
    widget.onChanged(_body.text);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.comment;
    final side = c['side'] == 'LEFT' ? 'old' : 'new';
    return Card(
      margin: const EdgeInsets.fromLTRB(96, 4, 8, 8),
      shape: widget.moving
          ? RoundedRectangleBorder(
              side: BorderSide(color: Theme.of(context).colorScheme.primary),
              borderRadius: BorderRadius.circular(12),
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${c['path']} · line ${c['line']} ($side)',
              style: Theme.of(context).textTheme.labelSmall,
            ),
            TextField(
              controller: _body,
              minLines: 2,
              maxLines: 10,
              decoration: InputDecoration(
                hintText: 'Your comment (markdown)',
                errorText: _body.text.trim().isEmpty ? 'Write something' : null,
              ),
              onChanged: (t) {
                setState(() {});
                widget.onChanged(t);
              },
            ),
            Wrap(
              alignment: WrapAlignment.end,
              children: [
                if (widget.row != null && c['side'] == 'RIGHT')
                  TextButton.icon(
                    onPressed: _suggest,
                    icon: const Icon(Icons.edit_note),
                    label: const Text('Suggest a change'),
                  ),
                TextButton.icon(
                  onPressed: widget.onMove,
                  icon: const Icon(Icons.open_with),
                  label: Text(widget.moving ? 'Stop moving' : 'Move'),
                ),
                TextButton.icon(
                  onPressed: widget.onDelete,
                  icon: const Icon(Icons.delete_outline),
                  label: const Text('Delete'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
