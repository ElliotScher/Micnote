// Tasks (stage 4 §4.7): Google Tasks and Microsoft To Do, on the email
// accounts' sign-in. Each lists your lists, makes a task, finds one an
// earlier run made, and deletes one.
//
// Neither takes a key of ours to refuse a second copy, so a retry looks
// first (§4.2): in To Do, for the task linked to the action's key (a
// linkedResource, out of sight); in Google Tasks, which has nowhere hidden
// to put it, for a task with the same title and notes changed in the last
// day.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../email/accounts.dart';
import '../email/senders.dart';

class TaskList {
  const TaskList(this.id, this.name, {this.isDefault = false});

  final String id;
  final String name;
  final bool isDefault;
}

/// A task as the draft has it.
class TaskDraft {
  const TaskDraft({required this.title, this.due, this.notes = ''});

  final String title;
  final DateTime? due;
  final String notes;
}

abstract interface class TaskService {
  /// Whether it keeps only the date of a due time (Google Tasks).
  bool get dateOnly;

  Future<List<TaskList>> lists(EmailAccount a);

  /// The task an earlier run made, as `create` returns it; null if none.
  Future<Map<String, Object?>?> find(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  );

  /// Makes it; {provider, list_id, task_id}.
  Future<Map<String, Object?>> create(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  );

  Future<void> delete(EmailAccount a, Map<String, Object?> result);
}

const _timeout = Duration(seconds: 30);

Map<String, Object?> _json(String body) =>
    jsonDecode(body) as Map<String, Object?>;

Future<http.Response> _send(
  http.Client client,
  EmailAccounts accounts,
  EmailAccount a,
  String method,
  Uri url, [
  Object? body,
]) => authorized(accounts, a, (token) {
  final r = http.Request(method, url)
    ..headers['authorization'] = 'Bearer $token';
  if (body != null) {
    r
      ..headers['content-type'] = 'application/json'
      ..body = jsonEncode(body);
  }
  return client.send(r).then(http.Response.fromStream).timeout(_timeout);
});

class GoogleTasks implements TaskService {
  GoogleTasks(this.client, this.accounts, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final http.Client client;
  final EmailAccounts accounts;
  final DateTime Function() _now;

  static const _base = 'https://tasks.googleapis.com/tasks/v1';

  Future<Map<String, Object?>> _ok(
    EmailAccount a,
    String method,
    Uri url, [
    Object? body,
  ]) async {
    final r = await _send(client, accounts, a, method, url, body);
    if (r.statusCode != 200) {
      throw httpFailure('Google Tasks', r.statusCode, r.body);
    }
    return _json(r.body);
  }

  @override
  bool get dateOnly => true;

  @override
  Future<List<TaskList>> lists(EmailAccount a) async {
    final j = await _ok(
      a,
      'GET',
      Uri.parse('$_base/users/@me/lists?maxResults=100'),
    );
    final items = j['items'] as List<Object?>? ?? const [];
    // The first is the default one.
    return [
      for (final (i, l) in items.cast<Map<String, Object?>>().indexed)
        TaskList('${l['id']}', '${l['title']}', isDefault: i == 0),
    ];
  }

  Map<String, Object?> _result(String list, Map<String, Object?> task) => {
    'provider': 'gmail',
    'list_id': list,
    'task_id': task['id'],
  };

  @override
  Future<Map<String, Object?>?> find(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  ) async {
    final j = await _ok(
      a,
      'GET',
      Uri.parse('$_base/lists/$list/tasks').replace(
        queryParameters: {
          'showCompleted': 'true',
          'showHidden': 'true',
          'maxResults': '100',
          'updatedMin': _now()
              .subtract(const Duration(days: 1))
              .toUtc()
              .toIso8601String(),
        },
      ),
    );
    for (final task in (j['items'] as List<Object?>? ?? const [])) {
      final m = task! as Map<String, Object?>;
      if (m['title'] == t.title && '${m['notes'] ?? ''}' == t.notes) {
        return _result(list, m);
      }
    }
    return null;
  }

  /// Google keeps only the date: the due day, at midnight UTC.
  static String dueDate(DateTime due) {
    final l = due.toLocal();
    return DateTime.utc(l.year, l.month, l.day).toIso8601String();
  }

  @override
  Future<Map<String, Object?>> create(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  ) async => _result(
    list,
    await _ok(a, 'POST', Uri.parse('$_base/lists/$list/tasks'), {
      'title': t.title,
      if (t.notes.isNotEmpty) 'notes': t.notes,
      if (t.due case final d?) 'due': dueDate(d),
    }),
  );

  @override
  Future<void> delete(EmailAccount a, Map<String, Object?> result) async {
    final r = await _send(
      client,
      accounts,
      a,
      'DELETE',
      Uri.parse('$_base/lists/${result['list_id']}/tasks/${result['task_id']}'),
    );
    if (r.statusCode != 204 && r.statusCode != 404) {
      throw httpFailure('Google Tasks', r.statusCode, r.body);
    }
  }
}

class GraphTasks implements TaskService {
  GraphTasks(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;

  static const _base = 'https://graph.microsoft.com/v1.0/me/todo/lists';

  @override
  bool get dateOnly => false;

  Future<Map<String, Object?>> _ok(
    EmailAccount a,
    String method,
    Uri url, [
    Object? body,
  ]) async {
    final r = await _send(client, accounts, a, method, url, body);
    if (r.statusCode != 200 && r.statusCode != 201) {
      throw httpFailure('Microsoft To Do', r.statusCode, r.body);
    }
    return _json(r.body);
  }

  @override
  Future<List<TaskList>> lists(EmailAccount a) async {
    final j = await _ok(a, 'GET', Uri.parse(_base));
    return [
      for (final l in (j['value'] as List<Object?>? ?? const []))
        TaskList(
          '${(l! as Map)['id']}',
          '${l['displayName']}',
          isDefault: l['wellknownListName'] == 'defaultList',
        ),
    ];
  }

  Map<String, Object?> _result(String list, Map<String, Object?> task) => {
    'provider': 'outlook',
    'list_id': list,
    'task_id': task['id'],
  };

  @override
  Future<Map<String, Object?>?> find(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  ) async {
    final j = await _ok(
      a,
      'GET',
      Uri.parse('$_base/$list/tasks').replace(
        queryParameters: {r'$expand': 'linkedResources', r'$top': '100'},
      ),
    );
    for (final task in (j['value'] as List<Object?>? ?? const [])) {
      final m = task! as Map<String, Object?>;
      final links = m['linkedResources'] as List<Object?>? ?? const [];
      if (links.any((l) => (l! as Map)['externalId'] == key)) {
        return _result(list, m);
      }
    }
    return null;
  }

  @override
  Future<Map<String, Object?>> create(
    EmailAccount a,
    String list,
    TaskDraft t,
    String key,
  ) async {
    Map<String, String> at(DateTime d) => {
      'dateTime': d.toUtc().toIso8601String().replaceAll('Z', ''),
      'timeZone': 'UTC',
    };
    return _result(
      list,
      await _ok(a, 'POST', Uri.parse('$_base/$list/tasks'), {
        'title': t.title,
        if (t.notes.isNotEmpty)
          'body': {'contentType': 'text', 'content': t.notes},
        // A reminder: due then, and To Do reminds you then.
        if (t.due case final d?) ...{
          'dueDateTime': at(d),
          'isReminderOn': true,
          'reminderDateTime': at(d),
        },
        'linkedResources': [
          {
            'applicationName': 'Micnote',
            'displayName': 'Micnote',
            'externalId': key,
          },
        ],
      }),
    );
  }

  @override
  Future<void> delete(EmailAccount a, Map<String, Object?> result) async {
    final r = await _send(
      client,
      accounts,
      a,
      'DELETE',
      Uri.parse('$_base/${result['list_id']}/tasks/${result['task_id']}'),
    );
    if (r.statusCode != 204 && r.statusCode != 404) {
      throw httpFailure('Microsoft To Do', r.statusCode, r.body);
    }
  }
}
