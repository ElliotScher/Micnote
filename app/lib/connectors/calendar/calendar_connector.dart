// The calendar connector (stage 4 §4.7): create_event on a Google or
// Microsoft account's calendar, using the sign-in its email has (with the
// calendar allowed). Undo deletes it; anyone invited is told it's cancelled.
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../../actions/connector.dart';
import '../email/accounts.dart';
import '../email/contacts.dart';
import '../email/email_connector.dart' show isEmailAddress;
import '../email/senders.dart' show ServiceRefused;
import '../when.dart';
import 'api.dart';
import 'calendar_editor.dart';

class CalendarConnector implements Connector {
  CalendarConnector({
    required this.accounts,
    required this.contacts,
    required this.services,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final EmailAccounts accounts;
  final ContactSearch contacts;
  final Map<EmailProvider, CalendarService> services;
  final DateTime Function() _now;

  /// How far ahead the planner is told when you're busy.
  static const lookAhead = Duration(days: 14);

  @override
  String get id => 'calendar';

  /// Built into the core (core/src/planner/connectors/calendar.json).
  @override
  Map<String, Object?>? get definition => null;

  @override
  Map<String, Fetcher> get fetchers => {
    // When you're busy over the next two weeks, on the default calendar,
    // so a drafted time doesn't clash; [] if no account allows it.
    'calendar.free_busy': (_) async {
      final (account, _) = await accounts.pick(AccountUse.calendar, null);
      if (account == null) return const <Object?>[];
      final from = _now();
      final busy = await services[account.provider]!.busy(
        account,
        from,
        from.add(lookAhead),
      );
      return [
        for (final b in busy)
          {'start': rfc3339Local(b.start), 'end': rfc3339Local(b.end)},
      ];
    },
  };

  @override
  Duration? sendWindow(String type) => null;

  @override
  Widget? editor(
    ActionView action,
    ValueChanged<Map<String, Object?>> onParamsChanged,
  ) => CalendarEditor(
    action: action,
    connector: this,
    onChanged: onParamsChanged,
  );

  static List<String> _list(Object? v) => v is List
      ? [
          for (final e in v)
            if ('$e'.trim().isNotEmpty) '$e'.trim(),
        ]
      : const [];

  static String _text(Map<String, Object?> p, String key) =>
      '${p[key] ?? ''}'.trim();

  @override
  Future<List<FieldError>> validate(ActionView a) async {
    final p = a.params;
    final errors = <FieldError>[];
    final (_, problem) = await accounts.pick(
      AccountUse.calendar,
      p['account_id'] as String?,
    );
    if (problem != null) errors.add(FieldError('account_id', problem));
    if (_text(p, 'title').isEmpty) {
      errors.add(const FieldError('title', 'Add a title.'));
    }
    final start = parseWhen(p['start']);
    final end = parseWhen(p['end']);
    if (start == null) errors.add(const FieldError('start', 'Set the start.'));
    if (end == null) errors.add(const FieldError('end', 'Set the end.'));
    if (start != null && end != null && !end.isAfter(start)) {
      errors.add(const FieldError('end', 'The end must be after the start.'));
    }
    for (final addr in _list(p['attendees'])) {
      if (!isEmailAddress(addr)) {
        errors.add(FieldError('attendees', '"$addr" isn\'t an email address.'));
      }
    }
    return errors;
  }

  @override
  Future<ConfirmPreview> preview(ActionView a) async {
    final p = a.params;
    final (account, _) = await accounts.pick(
      AccountUse.calendar,
      p['account_id'] as String?,
    );
    final start = parseWhen(p['start']);
    final end = parseWhen(p['end']);
    final attendees = _list(p['attendees']);
    final lines = [
      if (start != null && end != null)
        'When: ${whenLabel(start)} to ${whenLabel(end)}',
      if (_text(p, 'location') case final l when l.isNotEmpty) 'Where: $l',
      if (attendees.isNotEmpty) 'Invited: ${attendees.join(', ')}',
    ];
    return ConfirmPreview(
      headline:
          'Add "${_text(p, 'title')}" to the calendar of '
          '${account?.address ?? '(no account)'}',
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final l in lines) Text(l),
          if (_text(p, 'notes') case final n when n.isNotEmpty) ...[
            const Divider(),
            SelectableText(n),
          ],
        ],
      ),
      warnings: [
        if (attendees.isNotEmpty)
          'Invitations are emailed to ${attendees.join(', ')}.',
      ],
    );
  }

  static EventDraft draftOf(Map<String, Object?> p) => EventDraft(
    title: _text(p, 'title'),
    start: parseWhen(p['start'])!,
    end: parseWhen(p['end'])!,
    attendees: _list(p['attendees']),
    location: _text(p, 'location'),
    notes: _text(p, 'notes'),
  );

  @override
  Future<ExecutionResult> execute(ActionView a, {bool retry = false}) async {
    final (account, problem) = await accounts.pick(
      AccountUse.calendar,
      a.params['account_id'] as String?,
    );
    if (account == null) throw ServiceRefused(problem!);
    // The service itself refuses a second event with the same key, so a
    // retry is the same call.
    final (result, url) = await services[account.provider]!.create(
      account,
      draftOf(a.params),
      a.idempotencyKey,
    );
    return ExecutionResult({
      ...result,
      'account_id': account.id,
      'invited': _list(a.params['attendees']).isNotEmpty,
    }, url: url);
  }

  @override
  bool canUndo(String type) => true;

  @override
  Future<void> undo(ActionView a, Map<String, Object?> result) async {
    final account = await accounts.find(result['account_id'] as String?);
    if (account == null) {
      throw StateError("The calendar's account isn't connected any more.");
    }
    await services[account.provider]!.delete(
      account,
      result,
      invited: result['invited'] == true,
    );
  }
}
