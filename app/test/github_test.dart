// The GitHub connector (stage 4 PR 5), with no network: GitHub's REST API
// and its device-flow sign-in behind a MockClient, the core behind a fake
// that keeps settings and the items' lookups.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:micnote/actions/action.dart';
import 'package:micnote/actions/action_editor.dart';
import 'package:micnote/actions/connector.dart';
import 'package:micnote/actions/providers.dart';
import 'package:micnote/actions/registry.dart';
import 'package:micnote/actions/runner.dart';
import 'package:micnote/connectors/credentials.dart';
import 'package:micnote/connectors/github/api.dart';
import 'package:micnote/connectors/github/auth.dart';
import 'package:micnote/connectors/github/github_connector.dart';
import 'package:micnote/connectors/github/pr_review/diff_parse.dart';
import 'package:micnote/connectors/github/pr_review/pr_review_editor.dart';
import 'package:micnote/connectors/github/pr_review/reanchor.dart';
import 'package:micnote/connectors/github/said.dart';
import 'package:micnote/connectors/oauth.dart';
import 'package:micnote/connectors/providers.dart';
import 'package:micnote/features/settings/github_section.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

import 'a11y.dart';

http.Response jsonResponse(
  Object? body, [
  int status = 200,
  Map<String, String> headers = const {},
]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json', ...headers},
);

/// GitHub, as routes: "METHOD /path" to an answer. Anything else is 404.
class FakeGitHub {
  final requests = <http.Request>[];
  final routes = <String, FutureOr<http.Response> Function(http.Request)>{};

  late final client = MockClient((r) async {
    requests.add(r);
    final route = routes['${r.method} ${r.url.path}'];
    return route == null
        ? jsonResponse({'message': 'Not Found'}, 404)
        : await route(r);
  });

  void on(String route, Object? body, [int status = 200]) =>
      routes[route] = (_) => jsonResponse(body, status);

  List<http.Request> to(String route) => [
    for (final r in requests)
      if ('${r.method} ${r.url.path}' == route) r,
  ];

  Map<String, Object?> bodyOf(String route) =>
      jsonDecode(to(route).last.body) as Map<String, Object?>;
}

/// The core: settings, the items' lookups, and edits of one action.
class GhCore implements CoreClient {
  final settings = <String, Object?>{};
  final calls = <String, List<Map<String, Object?>>>{};
  List<Map<String, Object?>> items = [];
  Object? failItems;
  Object? failSetContext;
  Object? failSettings;
  Completer<void>? holdItems;
  Map<String, Object?> action = {};

  @override
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    (calls[method] ??= []).add(params);
    switch (method) {
      case 'settings.get@1':
        if (failSettings case final e?) throw e;
        return {'key': params['key'], 'value': settings[params['key']]};
      case 'settings.set@1':
        settings[params['key']! as String] = params['value'];
        return params;
      case 'items.list@1':
        await holdItems?.future;
        if (failItems case final e?) throw e;
        return {'items': items};
      case 'items.set_context@1':
        if (failSetContext case final e?) throw e;
        for (final i in items) {
          if (i['id'] == params['item']) {
            i['context'] = {
              ...(i['context'] as Map<String, Object?>? ?? const {}),
              'pr': params['pr'],
            };
          }
        }
        return {'item': params['item']};
      case 'actions.move@1':
        action = {
          ...action,
          'revision': (action['revision']! as int) + 1,
          'draft': params['draft'],
        };
        return action;
      case 'planner.lookups@1':
        return {};
    }
    throw CoreException(CoreStatus.invalid, 'unknown_method', method);
  }

  @override
  Stream<Map<String, Object?>> get events => const Stream.empty();
  @override
  Future<int> submit(String method, [Map<String, Object?> params = const {}]) =>
      throw UnimplementedError();
  @override
  bool cancel(int job) => false;
  @override
  Future<void> close() async {}
}

Map<String, Object?> actionJson(
  String type,
  Map<String, Object?> params, {
  List<String> missing = const [],
}) => {
  'id': 1,
  'item': 10,
  'recording': 5,
  'connector': 'github',
  'type': type,
  'state': 'draft',
  'revision': 1,
  'risk': 'medium',
  'idempotency_key': 'KEY',
  'last_run': null,
  'draft': {
    'connector': 'github',
    'type': type,
    'schema_version': 1,
    'params': params,
    'missing_fields': missing,
  },
};

ActionView view(
  String type,
  Map<String, Object?> params, {
  List<String> missing = const [],
}) => ActionView(actionJson(type, params, missing: missing));

// A file's diff: rows are the hunk; " one" (1|1); "-two" (2|); "+TWO" (|2);
// "+three" (|3); " four" (3|4).
const patchA =
    '@@ -1,3 +1,4 @@\n one\n-two\n+TWO\n+three\n four\n\\ No newline at end of file';
// The next version: a line added before "three", so it moves to 4.
const patchB = '@@ -1,3 +1,5 @@\n one\n-two\n+TWO\n+new\n+three\n four';

/// The github.pr lookup's shape.
Map<String, Object?> lookup({
  String sha = 's1',
  String patch = patchA,
  String repo = 'me/proj',
  int number = 3,
}) => {
  'repo': repo,
  'number': number,
  'title': 'Fix it',
  'author': 'ann',
  'base': 'main',
  'head': 'fix',
  'head_sha': sha,
  'state': 'open',
  'description': 'desc',
  'files': [
    {'path': 'a.txt', 'status': 'modified', 'patch': patch},
    {'path': 'img.png', 'status': 'added'},
  ],
};

/// Serves the pull request as GitHub's API does.
void servePr(FakeGitHub gh, {String sha = 's1', String patch = patchA}) {
  gh.on('GET /repos/me/proj/pulls/3', {
    'title': 'Fix it',
    'user': {'login': 'ann'},
    'base': {'ref': 'main'},
    'head': {'ref': 'fix', 'sha': sha},
    'state': 'open',
    'body': 'desc',
  });
  gh.on('GET /repos/me/proj/pulls/3/files', [
    {'filename': 'a.txt', 'status': 'modified', 'patch': patch},
    {'filename': 'img.png', 'status': 'added'},
  ]);
}

Map<String, Object?> comment(
  int line, {
  String side = 'RIGHT',
  String path = 'a.txt',
  String body = 'Why?',
}) => {'path': path, 'line': line, 'side': side, 'body_markdown': body};

/// A connected account, a connector, and their fakes.
class Rig {
  Rig({bool connected = true}) {
    if (connected) {
      core.settings[GitHubAccount.setting] = 'octo';
      creds.values[credentialKey('github', 'octo')] = 'tok';
    }
  }

  final gh = FakeGitHub();
  final core = GhCore();
  final creds = MemoryCredentialStore();
  late final account = GitHubAccount(
    core: core,
    credentials: creds,
    client: gh.client,
  );
  late final api = GitHubApi(gh.client, account.token);
  late final connector = GitHubConnector(
    account: account,
    api: api,
    core: core,
  );

  /// The action's item, with a pull request kept, or none.
  void item({Map<String, Object?>? pr}) => core.items = [
    {
      'id': 10,
      'recording': 5,
      'context': {'pr': ?pr},
    },
  ];
}

void main() {
  group('diff', () {
    test('rows, their numbers, and which side takes a comment', () {
      final rows = parsePatch('$patchA\n');
      expect(
        [for (final r in rows) r.kind],
        [
          RowKind.hunk,
          RowKind.context,
          RowKind.removed,
          RowKind.added,
          RowKind.added,
          RowKind.context,
          RowKind.note,
        ],
      );
      expect(rows[0].text, '@@ -1,3 +1,4 @@');
      expect(rows[0].defaultSide, isNull);
      expect(rows[6].defaultSide, isNull);
      expect((rows[1].oldLine, rows[1].newLine), (1, 1));
      expect(rows[1].defaultSide, Side.right);
      expect((rows[2].oldLine, rows[2].newLine), (2, null));
      expect(rows[2].defaultSide, Side.left);
      expect(rows[2].lineOn(Side.right), isNull);
      expect(rows[3].defaultSide, Side.right);
      expect(rows[5].lineOn(Side.left), 3);
      expect(rows[5].lineOn(Side.right), 4);
    });

    test('lines outside a hunk, and headers that aren\'t one', () {
      for (final bad in [
        '@@ nonsense',
        '@@ -1,2',
        '@@ x +1 @@',
        '@@ -1,2,3 +1 @@',
        '@@ -a +1 @@',
        '@@ --1 +1 @@',
        '@@ -1,x +1 @@',
        '@@ -1 +b @@',
      ]) {
        expect(parsePatch('$bad\n line\n+added'), isEmpty, reason: bad);
      }
      expect(parsePatch(' before\n\n@@ -5 +7 @@\n x').length, 2);
      expect(parsePatch('@@ -5 +7 @@\n x')[1].newLine, 7);
    });

    test('files and whether a line is on them', () {
      expect(filesOf(null), isEmpty);
      final files = filesOf({
        'files': [
          {'path': 'a.txt', 'status': 'modified', 'patch': patchA},
          {'path': 'bin', 'status': 'added'},
          {'status': 'removed'},
          'junk',
        ],
      });
      expect([for (final f in files) f.path], ['a.txt', 'bin']);
      expect(files[1].hasPatch, isFalse);
      expect(files[1].rows, isEmpty);
      expect(
        filesOf({
          'files': [
            {'path': 'x'},
          ],
        }).single.status,
        '',
      );
      expect(onDiff(files, 'a.txt', Side.right, 3), isTrue);
      expect(onDiff(files, 'a.txt', Side.left, 3), isTrue);
      expect(onDiff(files, 'a.txt', Side.left, 4), isFalse);
      expect(onDiff(files, 'b.txt', Side.right, 1), isFalse);
      expect(sideNamed('LEFT'), Side.left);
      expect(sideNamed('RIGHT'), Side.right);
      expect(sideNamed(3), isNull);
      expect(sideName(Side.left), 'LEFT');
      expect(sideName(Side.right), 'RIGHT');
    });

    test('re-anchoring follows a line\'s text to the nearest copy', () {
      final before = filesOf(lookup());
      final after = filesOf(lookup(patch: patchB));
      final r = reanchor(
        [
          comment(3), // "three": 3 → 4
          comment(2), // "TWO": stays
          comment(2, side: 'LEFT'), // "two", removed: stays
          comment(9), // not on the old diff
          comment(1, path: 'gone.txt'),
          {'path': 'a.txt', 'line': 1},
          {'path': 'a.txt', 'line': 'x', 'side': 'RIGHT'},
        ],
        before,
        after,
      );
      expect([for (final c in r.comments) c['line']], [4, 2, 2, 9, 1, 1, 'x']);
      expect(r.comments[0]['body_markdown'], 'Why?');
      expect(r.flagged, [3, 4, 5, 6]);
      // A line whose text is gone; a file gone from the new diff.
      final gone = reanchor(
        [comment(3)],
        before,
        filesOf(lookup(patch: '@@ -1 +1 @@\n-one\n+uno')),
      );
      expect(gone.flagged, [0]);
      expect(reanchor([comment(3)], before, const []).flagged, [0]);
      // The nearest of two copies.
      final twice = reanchor(
        [comment(3)],
        before,
        filesOf(
          lookup(
            patch: '@@ -1 +1,9 @@\n+three\n+x\n+x\n+three\n+x\n+x\n+x\n+three',
          ),
        ),
      );
      expect(twice.comments.single['line'], 4);
    });
  });

  group('what was said', () {
    test('a pull request\'s number', () {
      for (final (said, n) in [
        ('review PR 12 on micnote', 12),
        ('Pull Request number 7', 7),
        ('pull request 8.', 8),
        ('look at #3', 3),
        ('pr#4 please', 4),
        ('PR number 5', 5),
        ('the upr 12 thing', null),
        ('sprint 5', null),
        ('PR 12a', null),
        ('pr 0', null),
        ('pr abc', null),
        ('nothing here', null),
        ('pr', null),
      ]) {
        expect(saidPrNumber(said), n, reason: said);
      }
    });

    test('the one repository named', () {
      const repos = ['me/micnote', 'me/other', 'you/other', 'me/micnote-x'];
      expect(namedRepo('review PR 2 on micnote', repos), 'me/micnote');
      expect(namedRepo('on me/micnote-x', repos), 'me/micnote-x');
      expect(namedRepo('on other', repos), isNull, reason: 'two of them');
      expect(namedRepo('on you/other', repos), 'you/other');
      expect(namedRepo('on mymicnote', repos), isNull);
      expect(namedRepo('nothing', repos), isNull);
      expect(namedRepo('', const ['/']), isNull);
    });
  });

  group('the REST client', () {
    late FakeGitHub gh;
    late GitHubApi api;
    setUp(() {
      gh = FakeGitHub();
      api = GitHubApi(gh.client, () async => 'tok');
    });

    test('sends the token and GitHub\'s headers, under any base', () async {
      gh.on('GET /api/v3/user', {'login': 'octo'});
      final enterprise = GitHubApi(
        gh.client,
        () async => 'tok',
        base: Uri.parse('https://ghe.example/api/v3/'),
      );
      expect(await enterprise.login(), 'octo');
      final r = gh.requests.single;
      expect(r.url.host, 'ghe.example');
      expect(r.headers['authorization'], 'Bearer tok');
      expect(r.headers['accept'], 'application/vnd.github+json');
      expect(r.headers['x-github-api-version'], '2022-11-28');
      gh.on('GET /user', ['not', 'a', 'user']);
      await expectLater(api.login(), throwsA(isA<GitHubRefused>()));
    });

    test('reads repositories, labels, people and milestones', () async {
      gh.on('GET /user/repos', [
        {'full_name': 'me/a', 'description': 'A'},
        {'full_name': 'me/b', 'description': null},
        {'full_name': ''},
        'junk',
      ]);
      expect(await api.repos(), [
        {'full_name': 'me/a', 'description': 'A'},
        {'full_name': 'me/b', 'description': ''},
      ]);
      expect(gh.requests.last.url.queryParameters, {
        'per_page': '100',
        'sort': 'pushed',
      });
      gh.on('GET /repos/me/a/labels', [
        {'name': 'bug'},
        {'name': ''},
      ]);
      expect(await api.labels('me/a'), ['bug']);
      gh.on('GET /repos/me/a/assignees', [
        {'login': 'ann'},
        {'id': 3},
      ]);
      expect(await api.assignees('me/a'), ['ann']);
      gh.on('GET /repos/me/a/milestones', [
        {'number': 2, 'title': 'v1'},
        {'number': 'x', 'title': 'bad'},
      ]);
      expect(await api.milestones('me/a'), [(2, 'v1')]);
      expect(gh.requests.last.url.queryParameters['state'], 'open');
      gh.on('GET /user/repos', {'not': 'a list'});
      expect(await api.repos(), isEmpty);
    });

    test('whether a repository is there', () async {
      gh.on('GET /repos/me/a', {'full_name': 'me/a'});
      expect(await api.repoExists('me/a'), isTrue);
      expect(await api.repoExists('me/none'), isFalse);
      gh.on('GET /repos/me/locked', {'message': 'Forbidden'}, 403);
      await expectLater(
        api.repoExists('me/locked'),
        throwsA(isA<GitHubRefused>().having((e) => e.status, 'status', 403)),
      );
    });

    test('a pull request, capped as the CLI caps it', () async {
      gh.on('GET /repos/me/a/pulls/3', {
        'title': 'T',
        'user': {'login': 'ann'},
        'base': {'ref': 'main'},
        'head': {'ref': 'fix', 'sha': 'abc'},
        'state': 'open',
        'body': 'x' * 3000,
      });
      gh.on('GET /repos/me/a/pulls/3/files', [
        {
          'filename': 'big.txt',
          'status': 'modified',
          'patch': '${'a' * 7990}\n${'b' * 100}',
        },
        {'filename': 'bin', 'status': 'added'},
        {'status': 'removed'},
        for (var i = 0; i < 60; i++) {'filename': 'f$i', 'status': 'added'},
      ]);
      final pr = await api.pullRequest('me/a', 3);
      expect(pr['head_sha'], 'abc');
      expect(pr['author'], 'ann');
      expect(pr['base'], 'main');
      expect(pr['head'], 'fix');
      expect((pr['description']! as String).length, maxDescription);
      final files = pr['files']! as List;
      expect(files.length, maxFiles - 1, reason: '50 read, one without a name');
      expect((files[0] as Map)['patch'], 'a' * 7990);
      expect((files[1] as Map).containsKey('patch'), isFalse);
      // A pull request GitHub answers oddly is empty, not a crash.
      gh.on('GET /repos/me/a/pulls/4', ['odd']);
      gh.on('GET /repos/me/a/pulls/4/files', {'odd': true});
      final odd = await api.pullRequest('me/a', 4);
      expect(odd['title'], '');
      expect(odd['author'], '');
      expect(odd['files'], isEmpty);
    });

    test('capping, and the marker', () {
      expect(capped('short', 10), 'short');
      expect(capped('ab\ncd\nef', 6), 'ab\ncd');
      expect(capped('abcdef', 3), 'abc');
      expect(markerFor('K'), '<!-- micnote:K -->');
      expect(withMarker('Hi  ', 'K'), 'Hi\n\n<!-- micnote:K -->');
      expect(withMarker(' ', 'K'), '<!-- micnote:K -->');
    });

    test('files, closes, comments, deletes and reviews', () async {
      gh.on('POST /repos/me/a/issues', {'number': 7, 'html_url': 'u7'}, 201);
      expect(
        await api.createIssue(
          'me/a',
          title: 'T',
          body: 'B',
          labels: ['bug'],
          assignees: ['ann'],
          milestone: 2,
        ),
        {'number': 7, 'html_url': 'u7'},
      );
      expect(gh.bodyOf('POST /repos/me/a/issues'), {
        'title': 'T',
        'body': 'B',
        'labels': ['bug'],
        'assignees': ['ann'],
        'milestone': 2,
      });
      expect(
        gh.requests.last.headers['content-type'],
        startsWith('application/json'),
      );
      await api.createIssue('me/a', title: 'T', body: 'B');
      expect(gh.bodyOf('POST /repos/me/a/issues'), {'title': 'T', 'body': 'B'});

      gh.on('PATCH /repos/me/a/issues/7', {});
      await api.closeIssue('me/a', 7);
      expect(gh.bodyOf('PATCH /repos/me/a/issues/7'), {
        'state': 'closed',
        'state_reason': 'not_planned',
      });

      gh.on('POST /repos/me/a/issues/7/comments', {'id': 99}, 201);
      expect(await api.comment('me/a', 7, 'Hi'), {'id': 99, 'html_url': ''});
      gh.routes['DELETE /repos/me/a/issues/comments/99'] = (_) =>
          http.Response('', 204);
      await api.deleteComment('me/a', 99);

      gh.on('POST /repos/me/a/pulls/3/reviews', {'id': 5, 'html_url': 'r'});
      await api.submitReview(
        'me/a',
        3,
        event: 'APPROVE',
        body: 'ok',
        comments: [comment(2)],
        commitId: 'abc',
      );
      expect(gh.bodyOf('POST /repos/me/a/pulls/3/reviews'), {
        'commit_id': 'abc',
        'event': 'APPROVE',
        'body': 'ok',
        'comments': [
          {'path': 'a.txt', 'line': 2, 'side': 'RIGHT', 'body': 'Why?'},
        ],
      });
      for (final sha in [null, '']) {
        await api.submitReview(
          'me/a',
          3,
          event: 'COMMENT',
          body: '',
          comments: const [],
          commitId: sha,
        );
        expect(
          gh
              .bodyOf('POST /repos/me/a/pulls/3/reviews')
              .containsKey('commit_id'),
          isFalse,
        );
      }
      gh.routes['POST /repos/me/a/pulls/3/reviews'] = (_) =>
          http.Response('not json', 200);
      expect(
        await api.submitReview(
          'me/a',
          3,
          event: 'COMMENT',
          body: 'x',
          comments: const [],
        ),
        {'id': null, 'html_url': ''},
      );
    });

    test('failures, sorted for the runner', () async {
      Future<Object?> fails(http.Response r) async {
        gh.routes['GET /user'] = (_) => r;
        try {
          await api.login();
        } on Object catch (e) {
          return e;
        }
        return null;
      }

      expect(
        await fails(jsonResponse({'message': 'Bad credentials'}, 401)),
        isA<ReconnectNeeded>(),
      );
      expect(await fails(jsonResponse({}, 429)), isA<RetryableError>());
      expect(
        await fails(jsonResponse({}, 403, {'x-ratelimit-remaining': '0'})),
        isA<RetryableError>(),
      );
      expect(
        await fails(
          jsonResponse({
            'message': 'You have exceeded a secondary rate limit',
          }, 403),
        ),
        isA<RetryableError>(),
      );
      final busy = await fails(jsonResponse({'message': 'oops'}, 502));
      expect('$busy', contains('502: oops'));
      expect('${await fails(http.Response('', 500))}', contains('(500)'));
      final refused = await fails(jsonResponse({'message': 'Invalid'}, 422));
      expect(refused, isA<GitHubRefused>());
      expect('$refused', 'GitHub said 422: Invalid');
      expect('${await fails(http.Response('<html>', 404))}', 'GitHub said 404');

      final offline = GitHubApi(
        MockClient((_) async => throw http.ClientException('no route')),
        () async => 'tok',
      );
      await expectLater(
        offline.login(),
        throwsA(
          isA<RetryableError>().having(
            (e) => e.message,
            'message',
            contains('no route'),
          ),
        ),
      );
      final slow = GitHubApi(
        MockClient((_) => Completer<http.Response>().future),
        () async => 'tok',
        timeout: const Duration(milliseconds: 10),
      );
      await expectLater(slow.login(), throwsA(isA<RetryableError>()));
    });

    test('finds what an earlier run made by its marker', () async {
      final mine = {'number': 4, 'body': 'x\n\n${markerFor('K')}'};
      gh.on('GET /repos/me/a/issues', [
        {'number': 1, 'body': null},
        mine,
      ]);
      expect(await api.findMarked('/repos/me/a/issues', 'K'), mine);
      expect(await api.findMarked('/repos/me/a/issues', 'other'), isNull);
      // On the last page of several.
      gh.routes['GET /repos/me/a/issues/1/comments'] = (r) =>
          r.url.queryParameters['page'] == '3'
          ? jsonResponse([mine])
          : jsonResponse(
              [
                {'id': 1, 'body': 'first'},
              ],
              200,
              {
                'link':
                    '<https://api.github.com/x?page=2>; rel="next", '
                    '<https://api.github.com/x?per_page=100&page=3>; rel="last"',
              },
            );
      expect(
        await api.findMarked(
          '/repos/me/a/issues/1/comments',
          'K',
          query: {'since': 'now'},
        ),
        mine,
      );
      expect(gh.requests.last.url.queryParameters, {
        'per_page': '100',
        'since': 'now',
        'page': '3',
      });
      // A last link without a page: the first page only.
      gh.routes['GET /repos/me/a/pulls/1/reviews'] = (_) => jsonResponse(
        [],
        200,
        {'link': '<https://api.github.com/x>; rel="last"'},
      );
      expect(await api.findMarked('/repos/me/a/pulls/1/reviews', 'K'), isNull);
    });
  });

  group('signing in', () {
    late FakeGitHub gh;
    late List<Duration> slept;
    var clock = DateTime(2026);
    GitHubDeviceFlow flow() => GitHubDeviceFlow(
      gh.client,
      clientId: 'cid',
      sleep: (d) async {
        slept.add(d);
        clock = clock.add(d);
      },
      now: () => clock,
    );
    setUp(() {
      gh = FakeGitHub();
      slept = [];
      clock = DateTime(2026);
    });

    void codeIs(Map<String, Object?> body) =>
        gh.on('POST /login/device/code', body);

    final code = {
      'device_code': 'dc',
      'user_code': 'WDJB-MJHT',
      'verification_uri': 'https://github.com/login/device',
      'expires_in': 900,
      'interval': 5,
    };

    test('only in a build with a client ID', () {
      expect(GitHubDeviceFlow.configured(gh.client), isNull);
      expect(
        GitHubDeviceFlow.configured(gh.client, id: 'cid')?.clientId,
        'cid',
      );
    });

    test('asks for a code, then waits for the yes', () async {
      codeIs(code);
      final answers = [
        {'error': 'authorization_pending'},
        {'error': 'slow_down', 'interval': 10},
        {'error': 'slow_down'},
        {'access_token': 'tok', 'token_type': 'bearer'},
      ];
      gh.routes['POST /login/oauth/access_token'] = (_) =>
          jsonResponse(answers.removeAt(0));
      final f = flow();
      final c = await f.start();
      expect(c.userCode, 'WDJB-MJHT');
      expect(c.verificationUri.host, 'github.com');
      expect(gh.requests.first.bodyFields, {
        'client_id': 'cid',
        'scope': 'repo',
      });
      expect(gh.requests.first.headers['accept'], 'application/json');
      expect(await f.poll(c), 'tok');
      expect(slept, [
        const Duration(seconds: 5),
        const Duration(seconds: 5),
        const Duration(seconds: 10),
        const Duration(seconds: 15),
      ]);
      expect(gh.requests.last.bodyFields, {
        'client_id': 'cid',
        'device_code': 'dc',
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
      });
      // GitHub's defaults when it doesn't say.
      codeIs(
        {...code}
          ..remove('expires_in')
          ..remove('interval'),
      );
      final d = await f.start();
      expect(d.interval, const Duration(seconds: 5));
      expect(d.expiresIn, const Duration(minutes: 15));
    });

    test('a code GitHub won\'t give', () async {
      Future<String> fails() async {
        try {
          await flow().start();
        } on OAuthFailed catch (e) {
          return e.message;
        }
        return '';
      }

      codeIs({'error': 'unauthorized_client', 'error_description': 'No app'});
      expect(await fails(), contains('No app'));
      codeIs({'error': 'x'});
      expect(await fails(), contains(': x'));
      codeIs({});
      expect(await fails(), contains('nothing'));
      codeIs({...code, 'verification_uri': 'http://evil.example/'});
      expect(await fails(), contains("isn't https"));
      gh.on('POST /login/device/code', code, 500);
      expect(await fails(), contains('500'));
      gh.routes['POST /login/device/code'] = (_) =>
          http.Response('<html>', 200);
      expect(await fails(), contains('200'));
      final offline = GitHubDeviceFlow(
        MockClient((_) async => throw http.ClientException('down')),
        clientId: 'cid',
      );
      await expectLater(
        offline.start(),
        throwsA(
          isA<OAuthFailed>().having((e) => e.message, 'm', contains('down')),
        ),
      );
    });

    test('ways waiting ends without a token', () async {
      codeIs(code);
      final f = flow();
      final c = await f.start();
      Future<String> ends(Object? answer, {bool Function()? stopped}) async {
        gh.routes['POST /login/oauth/access_token'] = (_) =>
            jsonResponse(answer);
        try {
          await f.poll(c, stopped: stopped);
        } on OAuthFailed catch (e) {
          return e.message;
        }
        return '';
      }

      expect(await ends({'error': 'expired_token'}), contains('expired'));
      expect(await ends({'error': 'access_denied'}), contains('cancelled'));
      expect(
        await ends({'error': 'bad', 'error_description': 'Bad thing'}),
        contains('Bad thing'),
      );
      expect(await ends({'error': 'bad'}), contains('bad'));
      expect(await ends({'access_token': ''}), contains('no token'));
      expect(await ends({}, stopped: () => true), contains('cancelled'));
      // The code runs out while it waits.
      final short = GitHubDeviceFlow(
        gh.client,
        clientId: 'cid',
        sleep: (d) async => clock = clock.add(const Duration(hours: 1)),
        now: () => clock,
      );
      await expectLater(
        short.poll(c),
        throwsA(
          isA<OAuthFailed>().having((e) => e.message, 'm', contains('expired')),
        ),
      );
    });

    test('the account: connect, token, disconnect', () async {
      final core = GhCore();
      final creds = MemoryCredentialStore();
      codeIs(code);
      gh.on('POST /login/oauth/access_token', {'access_token': 'tok'});
      gh.on('GET /user', {'login': 'octo'});
      final account = GitHubAccount(
        core: core,
        credentials: creds,
        client: gh.client,
        flow: flow(),
      );
      expect(await account.login(), isNull);
      await expectLater(account.token(), throwsA(isA<ReconnectNeeded>()));
      DeviceCode? shown;
      final opened = <Uri>[];
      expect(
        await account.connect((c) => shown = c, (u) async => opened.add(u)),
        'octo',
      );
      expect(shown?.userCode, 'WDJB-MJHT');
      expect(opened, [Uri.parse('https://github.com/login/device')]);
      expect(gh.to('GET /user').single.headers['authorization'], 'Bearer tok');
      expect(await account.login(), 'octo');
      expect(await account.token(), 'tok');
      // Connected again as someone else: the old token goes.
      gh.on('POST /login/oauth/access_token', {'access_token': 'tok2'});
      gh.on('GET /user', {'login': 'other'});
      await account.connect((_) {}, (_) async {});
      expect(creds.values, {credentialKey('github', 'other'): 'tok2'});
      // As the same one: replaced.
      gh.on('POST /login/oauth/access_token', {'access_token': 'tok3'});
      await account.connect((_) {}, (_) async {});
      expect(creds.values, {credentialKey('github', 'other'): 'tok3'});
      await account.disconnect();
      expect(creds.values, isEmpty);
      expect(await account.login(), isNull);
      await account.disconnect(); // nothing to forget
      // A login saved without its token.
      core.settings[GitHubAccount.setting] = 'ghost';
      await expectLater(account.token(), throwsA(isA<ReconnectNeeded>()));
      core.settings[GitHubAccount.setting] = '';
      expect(await account.login(), isNull);
      // A build without the client ID.
      final unset = GitHubAccount(
        core: core,
        credentials: creds,
        client: gh.client,
      );
      await expectLater(
        unset.connect((_) {}, (_) async {}),
        throwsA(isA<OAuthFailed>()),
      );
    });
  });

  group('the connector', () {
    test('what it is, and the lookups', () async {
      final rig = Rig();
      final c = rig.connector;
      expect(c.id, 'github');
      expect(c.definition, isNull);
      expect(c.sendWindow('review_pr'), GitHubConnector.reviewWindow);
      expect(c.sendWindow('create_issue'), isNull);
      expect(c.canUndo('create_issue'), isTrue);
      expect(c.canUndo('comment'), isTrue);
      expect(c.canUndo('review_pr'), isFalse);
      expect(c.fetchers.keys, ['github.repos', 'github.pr']);
      expect(c.editor(view('other', {}), (_) {}), isNull);

      // Repositories: asked once; asked again after a failure.
      rig.gh.on('GET /user/repos', {'message': 'down'}, 503);
      await expectLater(
        c.fetchers['github.repos']!({}),
        throwsA(isA<RetryableError>()),
      );
      rig.gh.on('GET /user/repos', [
        {'full_name': 'me/proj', 'description': ''},
        {'full_name': 'me/other', 'description': ''},
      ]);
      expect((await c.fetchers['github.repos']!({}))! as List, hasLength(2));
      expect(await c.repoNames(), ['me/proj', 'me/other']);
      expect(rig.gh.to('GET /user/repos'), hasLength(2));

      servePr(rig.gh, sha: 'abc');
      final pr = c.fetchers['github.pr']!;
      final got = await pr({'said': 'review PR 3 on proj', 'text': ''});
      expect((got! as Map)['head_sha'], 'abc');
      expect((got as Map)['repo'], 'me/proj');
      expect(await pr({'said': 'review the pull request on proj'}), isNull);
      expect(await pr({'text': 'review PR 3'}), isNull, reason: 'no repo');
    });

    test('the pull request kept with the item', () async {
      final rig = Rig();
      final a = view('review_pr', {});
      rig.item(pr: lookup());
      expect((await rig.connector.anchoredPr(a))?['head_sha'], 's1');
      rig.item();
      expect(await rig.connector.anchoredPr(a), isNull);
      rig.core.items = [
        {
          'id': 11,
          'context': {'pr': lookup()},
        },
      ];
      expect(await rig.connector.anchoredPr(a), isNull, reason: 'another item');
      rig.item();
      await rig.connector.anchor(a, lookup(sha: 'new'));
      expect(rig.core.calls['items.set_context@1']!.single['item'], 10);
      expect((await rig.connector.anchoredPr(a))?['head_sha'], 'new');
      expect(isRepoName('a/b'), isTrue);
      expect(isRepoName('a'), isFalse);
      expect(isRepoName(3), isFalse);
    });

    test('checks an issue', () async {
      final rig = Rig();
      rig.gh.on('GET /repos/me/proj', {});
      Future<List<String>> errors(Map<String, Object?> p, [Rig? r]) async => [
        for (final e in await (r ?? rig).connector.validate(
          view('create_issue', p),
        ))
          '${e.field}: ${e.message}',
      ];

      expect(await errors({'repo': 'me/proj', 'title': 'T'}), isEmpty);
      expect(await errors({'repo': 'me/proj'}), ['title: Give it a title.']);
      expect(await errors({'repo': 'me/proj', 'title': 'a\nb'}), [
        'title: The title is one line.',
      ]);
      expect(await errors({'title': 'T'}), ['repo: Choose a repository.']);
      expect(await errors({'repo': 'proj', 'title': 'T'}), [
        'repo: "proj" isn\'t a repository (owner/name).',
      ]);
      expect(await errors({'repo': 'me/gone', 'title': 'T'}), [
        "repo: me/gone isn't there, or isn't yours to see.",
      ]);
      rig.gh.on('GET /repos/me/busy', {}, 503);
      expect(await errors({'repo': 'me/busy', 'title': 'T'}), isEmpty);
      rig.gh.on('GET /repos/me/proj', {}, 401);
      expect(await errors({'repo': 'me/proj', 'title': 'T'}), [
        ': Reconnect your GitHub account: its token was refused.',
      ]);
      expect(
        await errors({'repo': 'me/proj', 'title': 'T'}, Rig(connected: false)),
        [': Connect a GitHub account in Settings first.'],
      );
    });

    test('checks a comment and a review', () async {
      final rig = Rig();
      rig.gh.on('GET /repos/me/proj', {});
      rig.item(pr: lookup());
      Future<List<String>> errors(String type, Map<String, Object?> p) async =>
          [
            for (final e in await rig.connector.validate(view(type, p)))
              '${e.field}: ${e.message}',
          ];

      final base = {'repo': 'me/proj', 'number': 3};
      expect(
        await errors('comment', {...base, 'body_markdown': 'Hi'}),
        isEmpty,
      );
      expect(
        await errors('comment', {'repo': 'me/proj', 'body_markdown': 'x'}),
        ['number: Which number?'],
      );
      expect(await errors('comment', base), [
        'body_markdown: Write the comment.',
      ]);

      final review = {...base, 'verdict': 'COMMENT', 'summary_markdown': 'S'};
      expect(await errors('review_pr', review), isEmpty);
      expect(
        await errors('review_pr', {...base, 'verdict': 'APPROVE'}),
        isEmpty,
        reason: 'an approval can be empty',
      );
      expect(await errors('review_pr', {...base, 'verdict': 'NOPE'}), [
        'verdict: Choose a verdict.',
        'summary_markdown: Write a summary or a comment (only an approval '
            'can be empty).',
      ]);
      expect(
        await errors('review_pr', {
          ...review,
          'summary_markdown': '',
          'comments': [comment(3), 'junk'],
        }),
        isEmpty,
        reason: 'a comment instead of a summary',
      );
      expect(
        await errors('review_pr', {
          ...review,
          'comments': [
            comment(3, body: ' '),
            comment(9),
            {'path': 'a.txt', 'line': 1},
            {
              'path': 'a.txt',
              'line': '1',
              'side': 'LEFT',
              'body_markdown': 'x',
            },
          ],
        }),
        [
          'comments: The comment on a.txt:3 is empty.',
          "comments: The comment on a.txt:9 isn't on a line of the diff: move "
              'it or delete it.',
          'comments: The comment on a.txt:1 is empty.',
          "comments: The comment on a.txt:1 isn't on a line of the diff: move "
              'it or delete it.',
          "comments: The comment on a.txt:1 isn't on a line of the diff: move "
              'it or delete it.',
        ],
      );
    });

    testWidgets('shows exactly what will happen', (tester) async {
      final rig = Rig();
      Future<ConfirmPreview> show(String type, Map<String, Object?> p) async {
        final preview = (await tester.runAsync(
          () => rig.connector.preview(view(type, p)),
        ))!;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: SingleChildScrollView(child: preview.body)),
          ),
        );
        return preview;
      }

      var p = await show('create_issue', {
        'repo': 'me/proj',
        'title': 'Crash',
        'body_markdown': 'It **crashes**.',
        'labels': ['bug', ' '],
        'assignees': ['ann'],
        'milestone': 2,
      });
      await tester.pumpAndSettle();
      await checkAccessibility(tester);
      expect(p.headline, 'File an issue in me/proj');
      expect(p.warnings, ['GitHub tells ann they were assigned.']);
      expect(find.text('Crash'), findsOneWidget);
      expect(find.text('Labels: bug'), findsOneWidget);
      expect(find.text('Assigned to ann'), findsOneWidget);
      expect(find.text('Milestone #2'), findsOneWidget);
      p = await show('create_issue', {'repo': 'me/proj', 'title': 'Crash'});
      expect(p.warnings, isEmpty);
      expect(find.textContaining('Labels'), findsNothing);

      p = await show('comment', {
        'repo': 'me/proj',
        'number': 3,
        'body_markdown': 'Fixed.',
      });
      expect(p.headline, 'Comment on me/proj#3');
      expect(p.warnings, ['Everyone who follows it is notified.']);

      for (final (verdict, headline, warning) in [
        ('APPROVE', 'Approve', 'This approves the pull request.'),
        ('REQUEST_CHANGES', 'Request changes', 'This asks for changes'),
        ('COMMENT', 'Comment', null),
        ('ODD', 'ODD', null),
      ]) {
        p = await show('review_pr', {
          'repo': 'me/proj',
          'number': 3,
          'verdict': verdict,
          'summary_markdown': 'Looks good.',
          'comments': [comment(3), comment(2, side: 'LEFT', body: 'Gone?')],
        });
        expect(p.headline, 'Review me/proj#3: $headline');
        expect(p.warnings.first, "A submitted review can't be taken back.");
        expect(p.warnings.length, warning == null ? 1 : 2);
        if (warning != null) expect(p.warnings.last, startsWith(warning));
      }
      expect(find.text('a.txt:3 (new): Why?'), findsOneWidget);
      expect(find.text('a.txt:2 (old): Gone?'), findsOneWidget);
    });

    test('files an issue, marked; a retry finds it', () async {
      final rig = Rig();
      rig.gh.on('POST /repos/me/proj/issues', {
        'number': 7,
        'html_url': 'https://github.com/me/proj/issues/7',
      }, 201);
      final a = view('create_issue', {
        'repo': 'me/proj',
        'title': 'Crash',
        'body_markdown': 'It crashes.',
        'labels': ['bug'],
        'milestone': 2,
      });
      final done = await rig.connector.execute(a);
      expect(done.result, {'repo': 'me/proj', 'number': 7});
      expect(done.url?.path, '/me/proj/issues/7');
      expect(rig.gh.bodyOf('POST /repos/me/proj/issues'), {
        'title': 'Crash',
        'body': 'It crashes.\n\n<!-- micnote:KEY -->',
        'labels': ['bug'],
        'milestone': 2,
      });
      // A retry: already there, so not filed twice.
      rig.gh.on('GET /repos/me/proj/issues', [
        {
          'number': 7,
          'body': 'It crashes.\n\n<!-- micnote:KEY -->',
          'html_url': 'u',
        },
      ]);
      final again = await rig.connector.execute(a, retry: true);
      expect(again.result, {
        'repo': 'me/proj',
        'number': 7,
        'already_done': true,
      });
      expect(rig.gh.to('POST /repos/me/proj/issues'), hasLength(1));
      expect(
        rig.gh.to('GET /repos/me/proj/issues').single.url.queryParameters,
        {
          'per_page': '100',
          'state': 'all',
          'sort': 'created',
          'direction': 'desc',
        },
      );
      // Not there: filed.
      rig.gh.on('GET /repos/me/proj/issues', []);
      await rig.connector.execute(a, retry: true);
      expect(rig.gh.to('POST /repos/me/proj/issues'), hasLength(2));
      // Undone by closing it.
      rig.gh.on('PATCH /repos/me/proj/issues/7', {});
      await rig.connector.undo(a, done.result);
      expect(rig.gh.bodyOf('PATCH /repos/me/proj/issues/7')['state'], 'closed');
    });

    test('comments, marked; a retry finds it; undo deletes it', () async {
      final rig = Rig();
      rig.gh.on('POST /repos/me/proj/issues/3/comments', {
        'id': 99,
        'html_url': 'u',
      }, 201);
      final a = view('comment', {
        'repo': 'me/proj',
        'number': 3,
        'body_markdown': 'Fixed.',
      });
      final done = await rig.connector.execute(a);
      expect(done.result, {'repo': 'me/proj', 'number': 3, 'id': 99});
      expect(
        rig.gh.bodyOf('POST /repos/me/proj/issues/3/comments')['body'],
        'Fixed.\n\n<!-- micnote:KEY -->',
      );
      rig.gh.on('GET /repos/me/proj/issues/3/comments', [
        {'id': 99, 'body': 'Fixed.\n\n<!-- micnote:KEY -->'},
      ]);
      expect(
        (await rig.connector.execute(a, retry: true)).result['already_done'],
        isTrue,
      );
      rig.gh.on('GET /repos/me/proj/issues/3/comments', []);
      await rig.connector.execute(a, retry: true);
      expect(rig.gh.to('POST /repos/me/proj/issues/3/comments'), hasLength(2));
      rig.gh.routes['DELETE /repos/me/proj/issues/comments/99'] = (_) =>
          http.Response('', 204);
      await rig.connector.undo(a, done.result);
      expect(
        rig.gh.to('DELETE /repos/me/proj/issues/comments/99'),
        hasLength(1),
      );
      // The result says which repository, else the draft does.
      await rig.connector.undo(a, {'id': 99});
      expect(
        rig.gh.to('DELETE /repos/me/proj/issues/comments/99'),
        hasLength(2),
      );
    });

    test('submits a review on the commit it was drafted on', () async {
      final rig = Rig();
      rig.item(pr: lookup(sha: 'abc'));
      rig.gh.on('POST /repos/me/proj/pulls/3/reviews', {
        'id': 5,
        'html_url': 'r',
      });
      final a = view('review_pr', {
        'repo': 'me/proj',
        'number': 3,
        'verdict': 'REQUEST_CHANGES',
        'summary_markdown': 'Two things.',
        'comments': [comment(3)],
      });
      final done = await rig.connector.execute(a);
      expect(done.result, {'repo': 'me/proj', 'number': 3, 'id': 5});
      expect(rig.gh.bodyOf('POST /repos/me/proj/pulls/3/reviews'), {
        'commit_id': 'abc',
        'event': 'REQUEST_CHANGES',
        'body': 'Two things.\n\n<!-- micnote:KEY -->',
        'comments': [
          {'path': 'a.txt', 'line': 3, 'side': 'RIGHT', 'body': 'Why?'},
        ],
      });
      rig.gh.on('GET /repos/me/proj/pulls/3/reviews', [
        {'id': 5, 'body': '<!-- micnote:KEY -->'},
      ]);
      expect((await rig.connector.execute(a, retry: true)).result['id'], 5);
      rig.gh.on('GET /repos/me/proj/pulls/3/reviews', []);
      await rig.connector.execute(a, retry: true);
      expect(rig.gh.to('POST /repos/me/proj/pulls/3/reviews'), hasLength(2));
      await expectLater(rig.connector.undo(a, done.result), throwsStateError);
    });
  });

  group('editors', () {
    /// Opens the action's editor as the app does, in a big window.
    Future<Rig> open(
      WidgetTester tester,
      String type,
      Map<String, Object?> params, {
      Rig? rig,
      List<String> missing = const [],
      bool settle = true,
    }) async {
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final r = rig ?? Rig();
      r.core.action = actionJson(type, params, missing: missing);
      final registry = ConnectorRegistry([r.connector]);
      final moves = ActionMoves(r.core);
      final tools = ActionTools(moves, ActionRunner(moves, registry), registry);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showActionEditor(
                context,
                ActionView(r.core.action),
                tools,
                debounce: const Duration(milliseconds: 10),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      if (settle) {
        await tester.pumpAndSettle();
        await checkAccessibility(tester);
      } else {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
      }
      return r;
    }

    Map<String, Object?> saved(Rig r) =>
        ((r.core.action['draft']! as Map)['params']! as Map)
            .cast<String, Object?>();

    Future<void> done(WidgetTester tester) async {
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    }

    testWidgets('an issue: repository, title, text, labels, people', (
      tester,
    ) async {
      final rig = Rig();
      rig.gh.on('GET /user/repos', [
        {'full_name': 'me/proj'},
        {'full_name': 'me/other'},
      ]);
      for (final repo in ['proj', 'other']) {
        rig.gh.on('GET /repos/me/$repo/labels', [
          {'name': 'bug'},
          {'name': 'docs'},
        ]);
        rig.gh.on('GET /repos/me/$repo/assignees', [
          {'login': 'ann'},
        ]);
        rig.gh.on('GET /repos/me/$repo/milestones', [
          {'number': 2, 'title': 'v1'},
        ]);
      }
      await open(
        tester,
        'create_issue',
        {
          'repo': 'me/proj',
          'body_markdown': 'It *crashes*.',
          'labels': ['bug'],
          'milestone': 2,
        },
        rig: rig,
        missing: ['title'],
      );
      expect(find.text('github · create_issue'), findsOneWidget);
      expect(find.text('Still needed'), findsOneWidget);
      expect(
        tester
            .widget<FilterChip>(find.widgetWithText(FilterChip, 'bug'))
            .selected,
        isTrue,
      );
      expect(find.text('v1'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Crash');
      for (final chip in ['docs', 'bug', 'ann']) {
        await tester.tap(find.widgetWithText(FilterChip, chip));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      await tester.tap(find.text('v1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('None').last);
      await tester.pumpAndSettle();
      // Preview, and back.
      await tester.tap(find.text('Preview'));
      await tester.pumpAndSettle();
      expect(find.textContaining('crashes'), findsOneWidget);
      await tester.tap(find.text('Write'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Description'),
        'Still crashes.',
      );
      // Another repository, chosen from your recent ones.
      await tester.enterText(
        find.widgetWithText(TextField, 'Repository'),
        'oth',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('me/other'));
      await tester.pumpAndSettle();
      await done(tester);
      final p = saved(rig);
      expect(p['repo'], 'me/other');
      expect(p['title'], 'Crash');
      expect(p['body_markdown'], 'Still crashes.');
      expect(p['labels'], ['docs']);
      expect(p['assignees'], ['ann']);
      expect(p['milestone'], isNull);
      expect(rig.gh.to('GET /repos/me/other/labels'), hasLength(1));
    });

    testWidgets('an issue whose repository can\'t be read', (tester) async {
      final rig = Rig();
      rig.gh.on('GET /user/repos', {}, 500);
      await open(tester, 'create_issue', {
        'repo': 'me/proj',
        'labels': ['mine'],
        'milestone': 9,
      }, rig: rig);
      expect(find.textContaining("aren't available now"), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'mine'), findsOneWidget);
      expect(find.text('None here.'), findsOneWidget, reason: 'no assignees');
      // Suggestions fail quietly.
      await tester.enterText(find.widgetWithText(TextField, 'Repository'), 'x');
      await tester.pumpAndSettle();
      expect(find.byType(ListTile), findsNothing);
      // Not a repository name: nothing to ask.
      await tester.enterText(
        find.widgetWithText(TextField, 'Repository'),
        'x/',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining("aren't available now"), findsOneWidget);
      await done(tester);
      expect(saved(rig)['repo'], 'x/');
    });

    testWidgets('a comment: repository, number, text', (tester) async {
      final rig = await open(
        tester,
        'comment',
        {'repo': 'me/proj'},
        missing: ['number', 'body_markdown'],
      );
      expect(find.text('Still needed'), findsNWidgets(2));
      await tester.enterText(
        find.widgetWithText(TextField, 'Issue or pull request number'),
        '12',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Comment'),
        'Fixed.',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Repository'),
        'me/x',
      );
      await tester.pumpAndSettle();
      await done(tester);
      expect(saved(rig), {
        'repo': 'me/x',
        'number': 12,
        'body_markdown': 'Fixed.',
      });
    });

    group('a review', () {
      Rig reviewRig({Map<String, Object?>? kept, String live = 's1'}) {
        final rig = Rig();
        rig.item(pr: kept);
        servePr(rig.gh, sha: live, patch: live == 's1' ? patchA : patchB);
        return rig;
      }

      final params = {
        'repo': 'me/proj',
        'number': 3,
        'verdict': 'COMMENT',
        'summary_markdown': 'A few things.',
      };

      testWidgets('comment on lines, suggest, move, delete', (tester) async {
        final rig = await open(tester, 'review_pr', {
          ...params,
          'comments': [comment(3)],
        }, rig: reviewRig(kept: lookup()));
        expect(find.text('github · review_pr'), findsOneWidget);
        expect(find.text('me/proj#3 · Fix it'), findsOneWidget);
        expect(find.text('a.txt · line 3 (new)'), findsOneWidget);
        expect(find.byType(MaterialBanner), findsNothing);
        expect(
          rig.core.calls['items.set_context@1'],
          hasLength(1),
          reason: 'GitHub\'s copy is kept: the same version',
        );
        // A comment on the removed line: the old side.
        await tester.tap(find.text('-two'));
        await tester.pumpAndSettle();
        expect(find.text('a.txt · line 2 (old)'), findsOneWidget);
        expect(find.text('Write something'), findsOneWidget);
        await tester.enterText(
          find.byWidgetPredicate(
            (w) =>
                w is TextField &&
                w.decoration?.hintText == 'Your comment (markdown)' &&
                w.controller!.text.isEmpty,
          ),
          'Why remove it?',
        );
        // A suggested change on the new line's comment.
        await tester.tap(find.text('Suggest a change'));
        await tester.pumpAndSettle();
        // Cards are in the diff's order: the old side's (under "-two"),
        // then line 3's. Line 3's moved to the context line " four".
        await tester.tap(find.text('Move').last);
        await tester.pumpAndSettle();
        expect(
          find.text('Tap the line to move the comment to.'),
          findsOneWidget,
        );
        expect(find.text('Stop moving'), findsOneWidget);
        await tester.tap(find.text(' four'));
        await tester.pumpAndSettle();
        expect(find.text('a.txt · line 4 (new)'), findsOneWidget);
        // The old side's, moved to an added line: it changes side.
        await tester.tap(find.text('Move').first);
        await tester.pump();
        await tester.tap(find.text('+TWO'));
        await tester.pumpAndSettle();
        expect(find.text('a.txt · line 2 (new)'), findsOneWidget);
        // Moving, then not.
        await tester.tap(find.text('Move').first);
        await tester.pump();
        await tester.tap(find.text('Stop moving'));
        await tester.pump();
        expect(find.text('Stop moving'), findsNothing);
        // A comment added (first, on line 1) and deleted.
        await tester.tap(find.text(' one'));
        await tester.pumpAndSettle();
        expect(find.text('a.txt · line 1 (new)'), findsOneWidget);
        await tester.tap(find.text('Delete').first);
        await tester.pumpAndSettle();
        expect(find.text('a.txt · line 1 (new)'), findsNothing);
        // The verdict, the summary, another file.
        await tester.tap(find.text('Approve'));
        await tester.enterText(
          find.widgetWithText(TextField, 'Summary'),
          'OK.',
        );
        await tester.tap(find.text('img.png'));
        await tester.pumpAndSettle();
        expect(find.textContaining("doesn't show this file"), findsOneWidget);
        await done(tester);
        final p = saved(rig);
        expect(p['verdict'], 'APPROVE');
        expect(p['summary_markdown'], 'OK.');
        expect(p['comments'], [
          comment(4, body: 'Why?\n\n```suggestion\nthree\n```'),
          comment(2, body: 'Why remove it?'),
        ]);
      });

      testWidgets('a pull request that moved: comments follow their lines', (
        tester,
      ) async {
        final rig = await open(tester, 'review_pr', {
          ...params,
          'comments': [comment(3), comment(2)],
        }, rig: reviewRig(kept: lookup(), live: 's2'));
        expect(find.byType(MaterialBanner), findsOneWidget);
        expect(rig.core.calls['items.set_context@1'], isNull);
        await tester.tap(find.text('Move them to the new version'));
        await tester.pumpAndSettle();
        expect(find.text('Moved to the new version.'), findsOneWidget);
        expect(find.byType(MaterialBanner), findsNothing);
        expect(find.text('a.txt · line 4 (new)'), findsOneWidget);
        expect(
          (rig.core.calls['items.set_context@1']!.single['pr']!
              as Map)['head_sha'],
          's2',
        );
        await done(tester);
        expect(
          [for (final c in saved(rig)['comments']! as List) (c as Map)['line']],
          [4, 2],
        );
      });

      for (final (n, said) in [
        (1, "1 comment couldn't be placed: move or delete it."),
        (2, "2 comments couldn't be placed: move or delete them."),
      ]) {
        testWidgets('comments that can\'t follow are listed ($n)', (
          tester,
        ) async {
          final rig = reviewRig(
            kept: lookup(patch: '@@ -1 +10,3 @@\n+gone\n+lost\n+x'),
            live: 's2',
          );
          await open(tester, 'review_pr', {
            ...params,
            'comments': [comment(10), if (n == 2) comment(11)],
          }, rig: rig);
          await tester.tap(find.text('Move them to the new version'));
          await tester.pumpAndSettle();
          expect(find.textContaining(said), findsOneWidget);
          expect(
            find.text('Not on a line of the diff: move or delete these.'),
            findsOneWidget,
          );
          expect(find.text('Suggest a change'), findsNothing);
          // Placed on a line.
          await tester.tap(find.text('Move').first);
          await tester.tap(find.text('+new'));
          await tester.pumpAndSettle();
          expect(find.text('a.txt · line 3 (new)'), findsOneWidget);
        });
      }

      testWidgets('none kept yet: GitHub\'s is kept', (tester) async {
        final rig = await open(tester, 'review_pr', params, rig: reviewRig());
        expect(rig.core.calls['items.set_context@1'], hasLength(1));
        expect(find.text('+three'), findsOneWidget);
      });

      testWidgets('another pull request\'s is kept: replaced', (tester) async {
        final rig = await open(
          tester,
          'review_pr',
          params,
          rig: reviewRig(kept: lookup(number: 4)),
        );
        expect(rig.core.calls['items.set_context@1'], hasLength(1));
      });

      testWidgets('another repository\'s is kept: replaced', (tester) async {
        final rig = await open(
          tester,
          'review_pr',
          params,
          rig: reviewRig(kept: lookup(repo: 'me/x')),
        );
        expect(rig.core.calls['items.set_context@1'], hasLength(1));
      });

      testWidgets('kept by the CLI, without its commit: same diff, kept', (
        tester,
      ) async {
        final rig = await open(
          tester,
          'review_pr',
          params,
          rig: reviewRig(kept: lookup()..remove('head_sha')),
        );
        expect(find.byType(MaterialBanner), findsNothing);
        expect(rig.core.calls['items.set_context@1'], hasLength(1));
      });

      testWidgets('GitHub can\'t be reached: the kept diff, and a note', (
        tester,
      ) async {
        final rig = Rig()..item(pr: lookup());
        await open(tester, 'review_pr', {
          ...params,
          'comments': [comment(3)],
        }, rig: rig);
        expect(
          find.textContaining("Couldn't get the pull request"),
          findsOneWidget,
        );
        expect(find.text('+three'), findsOneWidget);
        expect(find.byType(MaterialBanner), findsNothing);
      });

      testWidgets('the core can\'t keep it, or say what it kept', (
        tester,
      ) async {
        final rig = reviewRig()
          ..core.failItems = StateError('db')
          ..core.failSetContext = StateError('full');
        await open(tester, 'review_pr', params, rig: rig);
        expect(
          find.textContaining("Couldn't keep the pull request"),
          findsOneWidget,
        );
        expect(
          find.text('No diff to show: check the repository and number.'),
          findsOneWidget,
        );
      });

      testWidgets('moving to the new version fails', (tester) async {
        final rig = reviewRig(kept: lookup(), live: 's2');
        await open(tester, 'review_pr', params, rig: rig);
        rig.core.failSetContext = StateError('full');
        await tester.tap(find.text('Move them to the new version'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining("Couldn't move to the new version"),
          findsOneWidget,
        );
        expect(find.byType(MaterialBanner), findsOneWidget);
      });

      testWidgets('no repository yet: nothing to load', (tester) async {
        final rig = Rig()..item();
        rig.core.holdItems = Completer();
        await open(
          tester,
          'review_pr',
          {'verdict': 'COMMENT'},
          rig: rig,
          settle: false,
        );
        expect(find.text('Loading the pull request…'), findsOneWidget);
        expect(find.text('?#? · '), findsNothing);
        expect(find.text('?#?'), findsOneWidget);
        rig.core.holdItems!.complete();
        await tester.pumpAndSettle();
        expect(
          find.text('No diff to show: check the repository and number.'),
          findsOneWidget,
        );
      });

      testWidgets('closed before it loaded', (tester) async {
        final rig = Rig()..item();
        rig.core.holdItems = Completer();
        await open(tester, 'review_pr', params, rig: rig, settle: false);
        await tester.tap(find.text('Done'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        rig.core.holdItems!.complete();
        await tester.pumpAndSettle();
        expect(find.byType(PrReviewEditor), findsNothing);
      });

      test('the same version, by commit or by diff', () {
        expect(sameVersion(lookup(), lookup()), isTrue);
        expect(sameVersion(lookup(), lookup(sha: 's2')), isFalse);
        expect(sameVersion(lookup(sha: ''), lookup(sha: 's2')), isTrue);
        expect(
          sameVersion(lookup(sha: ''), lookup(sha: 's2', patch: patchB)),
          isFalse,
        );
      });
    });
  });

  group('Settings', () {
    Future<(GhCore, MemoryCredentialStore, List<Uri>)> pump(
      WidgetTester tester, {
      required FakeGitHub gh,
      GitHubDeviceFlow? flow,
      GhCore? core,
    }) async {
      final c = core ?? GhCore();
      final creds = MemoryCredentialStore();
      final opened = <Uri>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => c),
            credentialStoreProvider.overrideWithValue(creds),
            httpClientProvider.overrideWithValue(gh.client),
            githubDeviceFlowProvider.overrideWithValue(flow),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: GitHubSection(openBrowser: (u) async => opened.add(u)),
            ),
          ),
        ),
      );
      await tester.pump();
      return (c, creds, opened);
    }

    GitHubDeviceFlow flowFor(FakeGitHub gh, {bool Function()? hold}) =>
        GitHubDeviceFlow(gh.client, clientId: 'cid', sleep: (_) async {});

    void serveSignIn(FakeGitHub gh) {
      gh.on('POST /login/device/code', {
        'device_code': 'dc',
        'user_code': 'WDJB-MJHT',
        'verification_uri': 'https://github.com/login/device',
      });
      gh.on('POST /login/oauth/access_token', {'access_token': 'tok'});
      gh.on('GET /user', {'login': 'octo'});
    }

    testWidgets('a build without GitHub says so', (tester) async {
      await pump(tester, gh: FakeGitHub());
      await tester.pumpAndSettle();
      await checkAccessibility(tester);
      expect(find.text('No GitHub account connected yet.'), findsOneWidget);
      expect(find.textContaining("isn't set up in this build"), findsOneWidget);
      expect(
        tester.widget<OutlinedButton>(find.byType(OutlinedButton)).onPressed,
        isNull,
      );
    });

    testWidgets('connect with the code, then disconnect', (tester) async {
      final gh = FakeGitHub();
      serveSignIn(gh);
      final code = Completer<void>();
      gh.routes['POST /login/oauth/access_token'] = (_) async {
        await code.future;
        return jsonResponse({'access_token': 'tok'});
      };
      final (core, creds, opened) = await pump(
        tester,
        gh: gh,
        flow: flowFor(gh),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect GitHub'));
      await tester.pump();
      await tester.pump();
      expect(find.text('WDJB-MJHT'), findsOneWidget);
      expect(opened, [Uri.parse('https://github.com/login/device')]);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => null,
      );
      await tester.tap(find.byTooltip('Copy the code'));
      code.complete();
      await tester.pumpAndSettle();
      expect(find.text('Connected octo'), findsOneWidget);
      expect(find.text('octo'), findsOneWidget);
      expect(find.text('Connect another account'), findsOneWidget);
      expect(creds.values, {credentialKey('github', 'octo'): 'tok'});
      await tester.tap(find.byTooltip('Disconnect octo'));
      await tester.pumpAndSettle();
      expect(find.text('No GitHub account connected yet.'), findsOneWidget);
      expect(core.settings[GitHubAccount.setting], isNull);
    });

    testWidgets('a sign-in that fails says why', (tester) async {
      final gh = FakeGitHub();
      gh.on('POST /login/device/code', {
        'error': 'x',
        'error_description': 'No app',
      });
      await pump(tester, gh: gh, flow: flowFor(gh));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect GitHub'));
      await tester.pumpAndSettle();
      expect(find.textContaining('No app'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Connect GitHub'), findsOneWidget);
      // Something other than OAuth failing.
      gh.on('POST /login/device/code', {
        'device_code': 'dc',
        'user_code': 'C',
        'verification_uri': 'https://github.com/login/device',
      });
      gh.on('POST /login/oauth/access_token', {'access_token': 'tok'});
      gh.on('GET /user', {}, 500);
      await tester.tap(find.text('Connect GitHub'));
      await tester.pumpAndSettle();
      expect(find.textContaining('GitHub is busy'), findsOneWidget);
    });

    testWidgets('cancelled while waiting for the code', (tester) async {
      final gh = FakeGitHub();
      serveSignIn(gh);
      final code = Completer<void>();
      gh.routes['POST /login/device/code'] = (_) async {
        await code.future;
        return jsonResponse({
          'device_code': 'dc',
          'user_code': 'C',
          'verification_uri': 'https://github.com/login/device',
        });
      };
      final (core, _, _) = await pump(tester, gh: gh, flow: flowFor(gh));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect GitHub'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      code.complete();
      await tester.pumpAndSettle();
      expect(find.text('Connect GitHub'), findsOneWidget);
      expect(core.settings[GitHubAccount.setting], isNull);
    });

    testWidgets('cancelled just as GitHub said yes', (tester) async {
      final gh = FakeGitHub();
      serveSignIn(gh);
      final user = Completer<void>();
      gh.routes['GET /user'] = (_) async {
        await user.future;
        return jsonResponse({'login': 'octo'});
      };
      final (core, _, _) = await pump(tester, gh: gh, flow: flowFor(gh));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect GitHub'));
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      user.complete();
      await tester.pumpAndSettle();
      expect(find.text('Connected octo'), findsNothing);
      expect(find.text('No GitHub account connected yet.'), findsOneWidget);
      expect(core.settings[GitHubAccount.setting], isNull, reason: 'not kept');
    });

    testWidgets('a core that can\'t say', (tester) async {
      await pump(
        tester,
        gh: FakeGitHub(),
        core: GhCore()..failSettings = StateError('db'),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't check it"), findsOneWidget);
    });
  });

  test('the app has the GitHub connector', () async {
    final gh = FakeGitHub();
    final core = GhCore()..settings[GitHubAccount.setting] = 'octo';
    final creds = MemoryCredentialStore()
      ..values[credentialKey('github', 'octo')] = 'tok';
    final container = ProviderContainer(
      overrides: [
        coreProvider.overrideWith((ref) async => core),
        credentialStoreProvider.overrideWithValue(creds),
        httpClientProvider.overrideWithValue(gh.client),
      ],
    );
    addTearDown(container.dispose);
    expect(container.read(githubDeviceFlowProvider), isNull);
    final connectors = await container.read(connectorsProvider.future);
    expect(
      [for (final c in connectors) c.id],
      ['email', 'github', 'calendar', 'tasks'],
    );
    gh.on('GET /user/repos', []);
    final github = connectors[1] as GitHubConnector;
    await github.repos();
    expect(gh.requests.single.headers['authorization'], 'Bearer tok');
  });
}
