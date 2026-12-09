// The GitHub REST calls the connector makes (stage 4 §4.6), with the
// connected account's token. Only what the actions and their editors need:
// reading repositories, labels, assignees, milestones and a pull request;
// filing an issue, commenting, submitting a review; and closing or deleting
// what was made, to undo it.
//
// Failures are sorted as the runner needs them: no answer, a 5xx, 429 or a
// rate limit may work if tried again (RetryableError); 401 means the
// account has to be connected again (ReconnectNeeded); anything else is
// GitHub refusing (GitHubRefused).
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../actions/connector.dart';
import '../oauth.dart';

/// Caps on what a pull request's lookup keeps, the CLI's too
/// (core/cli/github.hpp): it goes into the planner's prompt, and the core
/// checks a review's comments against it at confirm.
const maxPatch = 8000;
const maxDescription = 2000;
const maxFiles = 50;

/// GitHub said no (a 404, a 422), and asking again won't change that.
class GitHubRefused implements Exception {
  const GitHubRefused(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() =>
      'GitHub said $status${message.isEmpty ? '' : ': $message'}';
}

/// The text up to `cap` characters, cut after a whole line.
String capped(String s, int cap) {
  if (s.length <= cap) return s;
  final eol = s.lastIndexOf('\n', cap);
  return s.substring(0, eol < 0 ? cap : eol);
}

/// The hidden line that marks what an action made (an issue, a comment, a
/// review), so a retry can find it instead of making it twice (§4.2).
String markerFor(String idempotencyKey) => '<!-- micnote:$idempotencyKey -->';

/// The text with the marker at its end.
String withMarker(String text, String idempotencyKey) {
  final t = text.trimRight();
  return '${t.isEmpty ? '' : '$t\n\n'}${markerFor(idempotencyKey)}';
}

class GitHubApi {
  GitHubApi(
    this._http,
    this._token, {
    Uri? base,
    this.timeout = const Duration(seconds: 30),
  }) : base = base ?? Uri.parse('https://api.github.com');

  final http.Client _http;

  /// The account's token; throws ReconnectNeeded when there's none.
  final Future<String> Function() _token;
  final Uri base;
  final Duration timeout;

  static String _text(Object? v) => v is String ? v : '';

  Uri _url(String path, [Map<String, String>? query]) => base.replace(
    path: '${base.path.replaceAll(RegExp(r'/$'), '')}$path',
    queryParameters: query,
  );

  /// One call; the decoded answer and its Link header.
  Future<(Object?, String)> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
  }) async {
    final req = http.Request(method, _url(path, query))
      ..headers.addAll({
        'authorization': 'Bearer ${await _token()}',
        'accept': 'application/vnd.github+json',
        'x-github-api-version': '2022-11-28',
      });
    if (body != null) {
      req
        ..headers['content-type'] = 'application/json'
        ..body = jsonEncode(body);
    }
    final http.Response r;
    try {
      r = await http.Response.fromStream(
        await _http.send(req).timeout(timeout),
      );
    } on TimeoutException {
      throw const RetryableError("GitHub didn't answer in time.");
    } on http.ClientException catch (e) {
      throw RetryableError("Couldn't reach GitHub: ${e.message}");
    }
    Object? decoded;
    try {
      decoded = r.body.isEmpty ? null : jsonDecode(r.body);
    } on FormatException {
      decoded = null;
    }
    if (r.statusCode >= 200 && r.statusCode < 300) {
      return (decoded, r.headers['link'] ?? '');
    }
    final message = decoded is Map ? _text(decoded['message']) : '';
    if (r.statusCode == 401) {
      throw const ReconnectNeeded('GitHub', ': its token was refused');
    }
    final limited =
        r.statusCode == 429 ||
        (r.statusCode == 403 &&
            (r.headers['x-ratelimit-remaining'] == '0' ||
                message.toLowerCase().contains('rate limit')));
    if (limited || r.statusCode >= 500) {
      throw RetryableError(
        'GitHub is busy (${r.statusCode}${message.isEmpty ? '' : ': $message'}); try again soon.',
      );
    }
    throw GitHubRefused(r.statusCode, message);
  }

  Future<Object?> _get(String path, [Map<String, String>? query]) async =>
      (await _send('GET', path, query: query)).$1;

  static List<Map<String, Object?>> _maps(Object? v) => [
    if (v is List)
      for (final e in v)
        if (e is Map<String, Object?>) e,
  ];

  /// The signed-in account's login.
  Future<String> login() async {
    final me = await _get('/user');
    final login = me is Map ? _text(me['login']) : '';
    if (login.isEmpty) {
      throw const GitHubRefused(200, 'no login for this token');
    }
    return login;
  }

  /// Your 100 most recently pushed repositories, newest first:
  /// [{full_name, description}].
  Future<List<Map<String, Object?>>> repos() async => [
    for (final r in _maps(
      await _get('/user/repos', {'per_page': '100', 'sort': 'pushed'}),
    ))
      if (_text(r['full_name']).isNotEmpty)
        {
          'full_name': _text(r['full_name']),
          'description': _text(r['description']),
        },
  ];

  /// Whether the repository is there and yours to see.
  Future<bool> repoExists(String repo) async {
    try {
      await _get('/repos/$repo');
      return true;
    } on GitHubRefused catch (e) {
      if (e.status == 404) return false;
      rethrow;
    }
  }

  Future<List<String>> labels(String repo) async => [
    for (final l in _maps(
      await _get('/repos/$repo/labels', {'per_page': '100'}),
    ))
      if (_text(l['name']).isNotEmpty) _text(l['name']),
  ];

  /// Who issues there can be assigned to.
  Future<List<String>> assignees(String repo) async => [
    for (final u in _maps(
      await _get('/repos/$repo/assignees', {'per_page': '100'}),
    ))
      if (_text(u['login']).isNotEmpty) _text(u['login']),
  ];

  /// The open milestones: number and title.
  Future<List<(int, String)>> milestones(String repo) async => [
    for (final m in _maps(
      await _get('/repos/$repo/milestones', {
        'state': 'open',
        'per_page': '100',
      }),
    ))
      if (m['number'] case final int n) (n, _text(m['title'])),
  ];

  /// A pull request as the github.pr lookup gives it: {repo, number, title,
  /// author, base, head, head_sha, state, description, files: [{path,
  /// status, patch?}]}, the same shape as the CLI's, plus head_sha, the
  /// commit the diff is of.
  Future<Map<String, Object?>> pullRequest(String repo, int number) async {
    final path = '/repos/$repo/pulls/$number';
    final pr = await _get(path);
    final files = await _get('$path/files', {'per_page': '100'});
    final p = pr is Map ? pr : const {};
    String sub(String key, String field) =>
        p[key] is Map ? _text((p[key] as Map)[field]) : '';
    return {
      'repo': repo,
      'number': number,
      'title': _text(p['title']),
      'author': sub('user', 'login'),
      'base': sub('base', 'ref'),
      'head': sub('head', 'ref'),
      'head_sha': sub('head', 'sha'),
      'state': _text(p['state']),
      'description': capped(_text(p['body']), maxDescription),
      'files': [
        for (final f in _maps(files).take(maxFiles))
          if (_text(f['filename']).isNotEmpty)
            {
              'path': _text(f['filename']),
              'status': _text(f['status']),
              if (f['patch'] case final String patch)
                'patch': capped(patch, maxPatch),
            },
      ],
    };
  }

  /// Files an issue: {number, html_url}.
  Future<Map<String, Object?>> createIssue(
    String repo, {
    required String title,
    required String body,
    List<String> labels = const [],
    List<String> assignees = const [],
    int? milestone,
  }) async => _made(
    await _send(
      'POST',
      '/repos/$repo/issues',
      body: {
        'title': title,
        'body': body,
        if (labels.isNotEmpty) 'labels': labels,
        if (assignees.isNotEmpty) 'assignees': assignees,
        'milestone': ?milestone,
      },
    ),
    'number',
  );

  /// Closes an issue as not planned (an issue can't be deleted).
  Future<void> closeIssue(String repo, int number) => _send(
    'PATCH',
    '/repos/$repo/issues/$number',
    body: {'state': 'closed', 'state_reason': 'not_planned'},
  );

  /// Comments on an issue or pull request: {id, html_url}.
  Future<Map<String, Object?>> comment(
    String repo,
    int number,
    String body,
  ) async => _made(
    await _send(
      'POST',
      '/repos/$repo/issues/$number/comments',
      body: {'body': body},
    ),
    'id',
  );

  Future<void> deleteComment(String repo, int id) =>
      _send('DELETE', '/repos/$repo/issues/comments/$id');

  /// Submits a review in one call, its comments with it (all or nothing):
  /// {id, html_url}. `commitId` pins the diff the comments are on.
  Future<Map<String, Object?>> submitReview(
    String repo,
    int number, {
    required String event,
    required String body,
    required List<Map<String, Object?>> comments,
    String? commitId,
  }) async => _made(
    await _send(
      'POST',
      '/repos/$repo/pulls/$number/reviews',
      body: {
        'commit_id': ?(commitId == null || commitId.isEmpty ? null : commitId),
        'event': event,
        'body': body,
        'comments': [
          for (final c in comments)
            {
              'path': c['path'],
              'line': c['line'],
              'side': c['side'],
              'body': c['body_markdown'],
            },
        ],
      },
    ),
    'id',
  );

  static Map<String, Object?> _made((Object?, String) answer, String key) {
    final m = answer.$1 is Map ? answer.$1! as Map : const {};
    return {key: m[key], 'html_url': _text(m['html_url'])};
  }

  /// What an earlier run made, found by its marker: the issue (your recent
  /// ones), the comment (on that issue) or the review (on that pull
  /// request); null if it isn't there. A list is read from its first page
  /// and, when there are more, its last, where something new is.
  Future<Map<String, Object?>?> findMarked(
    String path,
    String idempotencyKey, {
    Map<String, String> query = const {},
  }) async {
    final marker = markerFor(idempotencyKey);
    final q = {'per_page': '100', ...query};
    final (first, link) = await _send('GET', path, query: q);
    final pages = [first];
    final last = RegExp(r'<([^>]*)>;\s*rel="last"').firstMatch(link);
    if (last != null) {
      final page = Uri.parse(last.group(1)!).queryParameters['page'];
      if (page != null) pages.add(await _get(path, {...q, 'page': page}));
    }
    for (final page in pages) {
      for (final item in _maps(page)) {
        if (_text(item['body']).contains(marker)) return item;
      }
    }
    return null;
  }
}
