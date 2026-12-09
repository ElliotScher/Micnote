// The tasks connector (stage 4 §4.7): create_reminder in a Google or
// Microsoft account's tasks (Google Tasks, Microsoft To Do), using the
// sign-in its email has (with tasks allowed). Undo deletes it.
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../../actions/connector.dart';
import '../email/accounts.dart';
import '../email/senders.dart' show ServiceRefused;
import '../when.dart';
import 'api.dart';
import 'tasks_editor.dart';

class TasksConnector implements Connector {
  TasksConnector({required this.accounts, required this.services});

  final EmailAccounts accounts;
  final Map<EmailProvider, TaskService> services;

  @override
  String get id => 'tasks';

  /// Built into the core (core/src/planner/connectors/tasks.json).
  @override
  Map<String, Object?>? get definition => null;

  @override
  Map<String, Fetcher> get fetchers => const {};

  @override
  Duration? sendWindow(String type) => null;

  @override
  Widget? editor(
    ActionView action,
    ValueChanged<Map<String, Object?>> onParamsChanged,
  ) => TasksEditor(action: action, connector: this, onChanged: onParamsChanged);

  static String _text(Map<String, Object?> p, String key) =>
      '${p[key] ?? ''}'.trim();

  /// The account's lists; null if it can't be used, [] if they can't be
  /// read just now.
  Future<List<TaskList>?> listsFor(String? accountId) async {
    final (account, _) = await accounts.pick(AccountUse.tasks, accountId);
    if (account == null) return null;
    try {
      return await services[account.provider]!.lists(account);
    } on Object {
      return const [];
    }
  }

  /// The list named (any case), or the default one if none is.
  static TaskList? listNamed(List<TaskList> lists, String name) {
    if (name.isEmpty) {
      return lists.where((l) => l.isDefault).firstOrNull ?? lists.firstOrNull;
    }
    return lists
        .where((l) => l.name.toLowerCase() == name.toLowerCase())
        .firstOrNull;
  }

  @override
  Future<List<FieldError>> validate(ActionView a) async {
    final p = a.params;
    final errors = <FieldError>[];
    final (account, problem) = await accounts.pick(
      AccountUse.tasks,
      p['account_id'] as String?,
    );
    if (problem != null) errors.add(FieldError('account_id', problem));
    if (_text(p, 'title').isEmpty) {
      errors.add(const FieldError('title', 'Add a title.'));
    }
    if (_text(p, 'due').isNotEmpty && parseWhen(p['due']) == null) {
      errors.add(const FieldError('due', "That isn't a date and time."));
    }
    final name = _text(p, 'list');
    if (account != null && name.isNotEmpty) {
      // A service that can't be reached doesn't block it: running checks
      // again.
      final lists = await listsFor(account.id);
      if (lists!.isNotEmpty && listNamed(lists, name) == null) {
        errors.add(FieldError('list', 'There\'s no list called "$name".'));
      }
    }
    return errors;
  }

  @override
  Future<ConfirmPreview> preview(ActionView a) async {
    final p = a.params;
    final (account, _) = await accounts.pick(
      AccountUse.tasks,
      p['account_id'] as String?,
    );
    final due = parseWhen(p['due']);
    final list = _text(p, 'list');
    final dateOnly = account != null && services[account.provider]!.dateOnly;
    return ConfirmPreview(
      headline:
          'Add "${_text(p, 'title')}" to '
          '${list.isEmpty ? 'the default list' : '"$list"'} in the tasks of '
          '${account?.address ?? '(no account)'}',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (due != null) Text('Due: ${whenLabel(due)}'),
          if (_text(p, 'notes') case final n when n.isNotEmpty) ...[
            const Divider(),
            SelectableText(n),
          ],
        ],
      ),
      warnings: [
        if (due != null && dateOnly)
          'Google Tasks keeps the date only, so it won\'t remind you at '
              'a time.',
      ],
    );
  }

  @override
  Future<ExecutionResult> execute(ActionView a, {bool retry = false}) async {
    final p = a.params;
    final (account, problem) = await accounts.pick(
      AccountUse.tasks,
      p['account_id'] as String?,
    );
    if (account == null) throw ServiceRefused(problem!);
    final service = services[account.provider]!;
    final name = _text(p, 'list');
    final list =
        listNamed(await service.lists(account), name) ??
        (throw ServiceRefused(
          name.isEmpty ? 'There are no lists.' : 'There\'s no list "$name".',
        ));
    final task = TaskDraft(
      title: _text(p, 'title'),
      due: parseWhen(p['due']),
      notes: _text(p, 'notes'),
    );
    final key = a.idempotencyKey;
    if (retry) {
      if (await service.find(account, list.id, task, key) case final found?) {
        return ExecutionResult({
          ...found,
          'account_id': account.id,
          'already_done': true,
        });
      }
    }
    return ExecutionResult({
      ...await service.create(account, list.id, task, key),
      'account_id': account.id,
    });
  }

  @override
  bool canUndo(String type) => true;

  @override
  Future<void> undo(ActionView a, Map<String, Object?> result) async {
    final account = await accounts.find(result['account_id'] as String?);
    if (account == null) {
      throw StateError("The task's account isn't connected any more.");
    }
    await services[account.provider]!.delete(account, result);
  }
}
