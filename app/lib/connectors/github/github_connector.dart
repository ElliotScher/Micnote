// The GitHub connector (stage 4 §4.6): file an issue, comment on an issue or
// pull request, review a pull request, all from the app.
// - Every issue, comment and review it makes carries a hidden marker with
//   the action's idempotency key, so a retry looks for it before making it
//   again (§4.2).
// - An issue is undone by closing it as not planned, a comment by deleting
//   it. A submitted review can't be taken back, so it waits 10 s first,
//   with Undo, like an email.
// - A review's comments are on the diff kept with its item (the lookup when
//   it was drafted, or when it was re-anchored). The core checks them
//   against it at confirm, and the review is submitted on that commit.
import 'package:flutter/material.dart';
import 'package:micnote_core/micnote_core.dart';

import '../../actions/action.dart';
import '../../actions/connector.dart';
import '../email/markdown_preview.dart';
import '../oauth.dart';
import 'api.dart';
import 'auth.dart';
import 'editors.dart';
import 'pr_review/diff_parse.dart';
import 'pr_review/pr_review_editor.dart';
import 'said.dart';

final _repo = RegExp(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$');

bool isRepoName(Object? s) => s is String && _repo.hasMatch(s);

const verdictLabels = {
  'COMMENT': 'Comment',
  'APPROVE': 'Approve',
  'REQUEST_CHANGES': 'Request changes',
};

class GitHubConnector implements Connector {
  GitHubConnector({
    required this.account,
    required this.api,
    required this.core,
  });

  final GitHubAccount account;
  final GitHubApi api;
  final CoreClient core;

  static const reviewWindow = Duration(seconds: 10);

  Future<List<Map<String, Object?>>>? _repos;

  @override
  String get id => 'github';

  /// Built into the core (core/src/planner/connectors/github.json).
  @override
  Map<String, Object?>? get definition => null;

  /// Your repositories, asked once (again after a failure).
  Future<List<Map<String, Object?>>> repos() async {
    try {
      return await (_repos ??= api.repos());
    } on Object {
      _repos = null;
      rethrow;
    }
  }

  Future<List<String>> repoNames() async => [
    for (final r in await repos()) r['full_name']! as String,
  ];

  @override
  Map<String, Fetcher> get fetchers => {
    'github.repos': (_) => repos(),
    // The pull request said ("review PR 12 on micnote"), in the one
    // repository named; nothing if either isn't clear.
    'github.pr': (item) async {
      final said = '${item['said'] ?? ''} ${item['text'] ?? ''}';
      final number = saidPrNumber(said);
      if (number == null) return null;
      final repo = namedRepo(said, await repoNames());
      return repo == null ? null : api.pullRequest(repo, number);
    },
  };

  @override
  Duration? sendWindow(String type) =>
      type == 'review_pr' ? reviewWindow : null;

  @override
  Widget? editor(
    ActionView action,
    ValueChanged<Map<String, Object?>> onParamsChanged,
  ) => switch (action.type) {
    'create_issue' => IssueEditor(
      action: action,
      connector: this,
      onChanged: onParamsChanged,
    ),
    'comment' => CommentEditor(
      action: action,
      connector: this,
      onChanged: onParamsChanged,
    ),
    'review_pr' => PrReviewEditor(
      action: action,
      connector: this,
      onChanged: onParamsChanged,
    ),
    _ => null,
  };

  /// The pull request kept with the action's item, if any.
  Future<Map<String, Object?>?> anchoredPr(ActionView a) async {
    final got = await core.call('items.list@1', {'recording': a.recording});
    for (final item in (got['items'] as List<Object?>? ?? const [])) {
      if (item
          case {
            'id': final int id,
            'context': {'pr': final Map<String, Object?> pr},
          }
          when id == a.item) {
        return pr;
      }
    }
    return null;
  }

  /// Keeps `pr` with the action's item: what its comments are checked
  /// against at confirm, and the commit it's submitted on.
  Future<void> anchor(ActionView a, Map<String, Object?> pr) =>
      core.call('items.set_context@1', {'item': a.item, 'pr': pr});

  static String _text(Map<String, Object?> p, String key) =>
      '${p[key] ?? ''}'.trim();

  static List<String> _list(Object? v) => [
    if (v is List)
      for (final e in v)
        if ('$e'.trim().isNotEmpty) '$e'.trim(),
  ];

  static List<Map<String, Object?>> commentsOf(Map<String, Object?> p) => [
    for (final c in (p['comments'] as List<Object?>? ?? const []))
      if (c is Map<String, Object?>) c,
  ];

  @override
  Future<List<FieldError>> validate(ActionView a) async {
    final p = a.params;
    final errors = <FieldError>[];
    if (await account.login() == null) {
      errors.add(
        const FieldError('', 'Connect a GitHub account in Settings first.'),
      );
    }
    final repo = _text(p, 'repo');
    if (!isRepoName(repo)) {
      errors.add(
        FieldError(
          'repo',
          repo.isEmpty
              ? 'Choose a repository.'
              : '"$repo" isn\'t a repository (owner/name).',
        ),
      );
    } else if (errors.isEmpty) {
      try {
        if (!await api.repoExists(repo)) {
          errors.add(
            FieldError('repo', "$repo isn't there, or isn't yours to see."),
          );
        }
      } on RetryableError {
        // Not known now: GitHub checks it again when it's done.
      } on ReconnectNeeded catch (e) {
        errors.add(FieldError('', '$e.'));
      }
    }
    if (a.type != 'create_issue' && ((p['number'] as int?) ?? 0) < 1) {
      errors.add(const FieldError('number', 'Which number?'));
    }
    switch (a.type) {
      case 'create_issue':
        final title = _text(p, 'title');
        if (title.isEmpty) {
          errors.add(const FieldError('title', 'Give it a title.'));
        } else if (title.contains('\n')) {
          errors.add(const FieldError('title', 'The title is one line.'));
        }
      case 'comment':
        if (_text(p, 'body_markdown').isEmpty) {
          errors.add(const FieldError('body_markdown', 'Write the comment.'));
        }
      case 'review_pr':
        errors.addAll(await _reviewErrors(a));
    }
    return errors;
  }

  Future<List<FieldError>> _reviewErrors(ActionView a) async {
    final p = a.params;
    final errors = <FieldError>[];
    final verdict = p['verdict'];
    if (!verdictLabels.containsKey(verdict)) {
      errors.add(const FieldError('verdict', 'Choose a verdict.'));
    }
    final comments = commentsOf(p);
    if (verdict != 'APPROVE' &&
        _text(p, 'summary_markdown').isEmpty &&
        comments.isEmpty) {
      errors.add(
        const FieldError(
          'summary_markdown',
          'Write a summary or a comment (only an approval can be empty).',
        ),
      );
    }
    final files = filesOf(await anchoredPr(a));
    for (final c in comments) {
      final where = '${c['path']}:${c['line']}';
      if (_text(c, 'body_markdown').isEmpty) {
        errors.add(FieldError('comments', 'The comment on $where is empty.'));
      }
      final side = sideNamed(c['side']);
      final line = c['line'];
      if (side == null ||
          line is! int ||
          !onDiff(files, '${c['path']}', side, line)) {
        errors.add(
          FieldError(
            'comments',
            "The comment on $where isn't on a line of the diff: move it or "
                'delete it.',
          ),
        );
      }
    }
    return errors;
  }

  @override
  Future<ConfirmPreview> preview(ActionView a) async {
    final p = a.params;
    final repo = _text(p, 'repo');
    final number = p['number'];
    final body = _text(p, 'body_markdown');
    switch (a.type) {
      case 'create_issue':
        final labels = _list(p['labels']);
        final assignees = _list(p['assignees']);
        return ConfirmPreview(
          headline: 'File an issue in $repo',
          body: _Preview(
            title: _text(p, 'title'),
            lines: [
              if (labels.isNotEmpty) 'Labels: ${labels.join(', ')}',
              if (assignees.isNotEmpty) 'Assigned to ${assignees.join(', ')}',
              if (p['milestone'] case final int m) 'Milestone #$m',
            ],
            markdown: body,
          ),
          warnings: [
            if (assignees.isNotEmpty)
              'GitHub tells ${assignees.join(', ')} they were assigned.',
          ],
        );
      case 'comment':
        return ConfirmPreview(
          headline: 'Comment on $repo#$number',
          body: _Preview(markdown: body),
          warnings: const ['Everyone who follows it is notified.'],
        );
      default:
        final verdict = '${p['verdict']}';
        final comments = commentsOf(p);
        return ConfirmPreview(
          headline:
              'Review $repo#$number: ${verdictLabels[verdict] ?? verdict}',
          body: _Preview(
            markdown: _text(p, 'summary_markdown'),
            lines: [
              for (final c in comments)
                '${c['path']}:${c['line']} (${c['side'] == 'LEFT' ? 'old' : 'new'}): '
                    '${_text(c, 'body_markdown')}',
            ],
          ),
          warnings: [
            "A submitted review can't be taken back.",
            if (verdict == 'APPROVE') 'This approves the pull request.',
            if (verdict == 'REQUEST_CHANGES')
              'This asks for changes: it can block merging.',
          ],
        );
    }
  }

  @override
  Future<ExecutionResult> execute(ActionView a, {bool retry = false}) async {
    final p = a.params;
    final repo = _text(p, 'repo');
    final number = p['number'] as int?;
    final key = a.idempotencyKey;
    ExecutionResult found(String idKey, Map<String, Object?> m) =>
        ExecutionResult({
          'repo': repo,
          idKey: m[idKey],
          'already_done': true,
        }, url: Uri.tryParse('${m['html_url'] ?? ''}'));
    ExecutionResult made(String idKey, Map<String, Object?> m) =>
        ExecutionResult({
          'repo': repo,
          'number': ?number,
          idKey: m[idKey],
        }, url: Uri.tryParse('${m['html_url']}'));
    switch (a.type) {
      case 'create_issue':
        if (retry) {
          // The newest first: a retry comes soon after the run it repeats.
          final m = await api.findMarked(
            '/repos/$repo/issues',
            key,
            query: {'state': 'all', 'sort': 'created', 'direction': 'desc'},
          );
          if (m != null) return found('number', m);
        }
        return made(
          'number',
          await api.createIssue(
            repo,
            title: _text(p, 'title'),
            body: withMarker(_text(p, 'body_markdown'), key),
            labels: _list(p['labels']),
            assignees: _list(p['assignees']),
            milestone: p['milestone'] as int?,
          ),
        );
      case 'comment':
        if (retry) {
          final m = await api.findMarked(
            '/repos/$repo/issues/$number/comments',
            key,
          );
          if (m != null) return found('id', m);
        }
        return made(
          'id',
          await api.comment(
            repo,
            number!,
            withMarker(_text(p, 'body_markdown'), key),
          ),
        );
      default:
        if (retry) {
          final m = await api.findMarked(
            '/repos/$repo/pulls/$number/reviews',
            key,
          );
          if (m != null) return found('id', m);
        }
        final pr = await anchoredPr(a);
        return made(
          'id',
          await api.submitReview(
            repo,
            number!,
            event: '${p['verdict']}',
            body: withMarker(_text(p, 'summary_markdown'), key),
            comments: commentsOf(p),
            commitId: pr?['head_sha'] as String?,
          ),
        );
    }
  }

  @override
  bool canUndo(String type) => type == 'create_issue' || type == 'comment';

  @override
  Future<void> undo(ActionView a, Map<String, Object?> result) async {
    final repo = '${result['repo'] ?? a.params['repo']}';
    switch (a.type) {
      case 'create_issue':
        await api.closeIssue(repo, result['number']! as int);
      case 'comment':
        await api.deleteComment(repo, result['id']! as int);
      default:
        throw StateError("A submitted review can't be taken back.");
    }
  }
}

class _Preview extends StatelessWidget {
  const _Preview({this.title = '', this.lines = const [], this.markdown = ''});

  final String title;
  final List<String> lines;
  final String markdown;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (title.isNotEmpty)
        Text(title, style: Theme.of(context).textTheme.titleSmall),
      for (final l in lines) Text(l),
      const Divider(),
      MarkdownPreview(markdown),
    ],
  );
}
