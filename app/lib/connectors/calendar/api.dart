// Calendars (stage 4 §4.7): Google Calendar and Microsoft Graph, on the
// email accounts' sign-in. Each makes an event, takes it back, and says
// when the user is busy (the planner's calendar.free_busy lookup).
//
// Making one twice is prevented by the service, keyed by the action's
// idempotency key (§4.2): Google takes an event id we choose and refuses a
// second with 409; Graph takes a transactionId and returns the first event
// for a repeat.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../email/accounts.dart';
import '../email/senders.dart';

/// An event as the draft has it.
class EventDraft {
  const EventDraft({
    required this.title,
    required this.start,
    required this.end,
    this.attendees = const [],
    this.location = '',
    this.notes = '',
  });

  final String title;
  final DateTime start;
  final DateTime end;
  final List<String> attendees;
  final String location;
  final String notes;
}

/// A busy stretch, in UTC.
typedef Busy = ({DateTime start, DateTime end});

abstract interface class CalendarService {
  /// Makes it; {provider, event_id, already_done?}, and where to see it.
  Future<(Map<String, Object?>, Uri?)> create(
    EmailAccount a,
    EventDraft e,
    String key,
  );

  /// Takes it back; the people invited are told it's cancelled.
  Future<void> delete(
    EmailAccount a,
    Map<String, Object?> result, {
    required bool invited,
  });

  Future<List<Busy>> busy(EmailAccount a, DateTime from, DateTime to);
}

const _timeout = Duration(seconds: 30);

Map<String, Object?> _json(String body) =>
    jsonDecode(body) as Map<String, Object?>;

/// Google's event ids are base32hex (0-9, a-v), 5 to 1024 long: the
/// idempotency key (a UUID, hex) without its dashes, after "mn".
String googleEventId(String key) =>
    'mn${key.toLowerCase().replaceAll(RegExp('[^0-9a-v]'), '')}';

class GoogleCalendar implements CalendarService {
  GoogleCalendar(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;

  static const _base = 'https://www.googleapis.com/calendar/v3';

  Future<http.Response> _call(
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

  Uri _events([String id = '', Map<String, String>? query]) =>
      Uri.parse('$_base/calendars/primary/events${id.isEmpty ? '' : '/$id'}')
          .replace(queryParameters: query);

  @override
  Future<(Map<String, Object?>, Uri?)> create(
    EmailAccount a,
    EventDraft e,
    String key,
  ) async {
    final id = googleEventId(key);
    final r = await _call(
      a,
      'POST',
      _events('', {'sendUpdates': e.attendees.isEmpty ? 'none' : 'all'}),
      {
        'id': id,
        'summary': e.title,
        'start': {'dateTime': e.start.toUtc().toIso8601String()},
        'end': {'dateTime': e.end.toUtc().toIso8601String()},
        if (e.attendees.isNotEmpty)
          'attendees': [
            for (final p in e.attendees) {'email': p},
          ],
        if (e.location.isNotEmpty) 'location': e.location,
        if (e.notes.isNotEmpty) 'description': e.notes,
      },
    );
    if (r.statusCode == 409) {
      // Made by an earlier run: that one, as it is.
      final got = await _call(a, 'GET', _events(id));
      if (got.statusCode != 200) {
        throw httpFailure('Google Calendar', got.statusCode, got.body);
      }
      return _made(_json(got.body), already: true);
    }
    if (r.statusCode != 200) {
      throw httpFailure('Google Calendar', r.statusCode, r.body);
    }
    return _made(_json(r.body));
  }

  static (Map<String, Object?>, Uri?) _made(
    Map<String, Object?> j, {
    bool already = false,
  }) => (
    {
      'provider': 'gmail',
      'event_id': j['id'],
      'already_done': ?(already ? true : null),
    },
    Uri.tryParse('${j['htmlLink'] ?? ''}'),
  );

  @override
  Future<void> delete(
    EmailAccount a,
    Map<String, Object?> result, {
    required bool invited,
  }) async {
    final r = await _call(
      a,
      'DELETE',
      _events('${result['event_id']}', {
        'sendUpdates': invited ? 'all' : 'none',
      }),
    );
    // 410: already deleted.
    if (r.statusCode != 204 && r.statusCode != 410) {
      throw httpFailure('Google Calendar', r.statusCode, r.body);
    }
  }

  @override
  Future<List<Busy>> busy(EmailAccount a, DateTime from, DateTime to) async {
    final r = await _call(a, 'POST', Uri.parse('$_base/freeBusy'), {
      'timeMin': from.toUtc().toIso8601String(),
      'timeMax': to.toUtc().toIso8601String(),
      'items': [
        {'id': 'primary'},
      ],
    });
    if (r.statusCode != 200) {
      throw httpFailure('Google Calendar', r.statusCode, r.body);
    }
    final cal =
        ((_json(r.body)['calendars'] as Map?)?['primary'] as Map?) ?? const {};
    return [
      for (final b in (cal['busy'] as List<Object?>? ?? const []))
        (
          start: DateTime.parse((b! as Map)['start'] as String).toUtc(),
          end: DateTime.parse(b['end'] as String).toUtc(),
        ),
    ];
  }
}

class GraphCalendar implements CalendarService {
  GraphCalendar(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;

  static const _base = 'https://graph.microsoft.com/v1.0/me';

  Future<http.Response> _call(
    EmailAccount a,
    String method,
    String path, [
    Object? body,
  ]) => authorized(accounts, a, (token) {
    final r = http.Request(method, Uri.parse('$_base$path'))
      ..headers['authorization'] = 'Bearer $token'
      // Times in what Graph sends back are UTC.
      ..headers['prefer'] = 'outlook.timezone="UTC"';
    if (body != null) {
      r
        ..headers['content-type'] = 'application/json'
        ..body = jsonEncode(body);
    }
    return client.send(r).then(http.Response.fromStream).timeout(_timeout);
  });

  /// Graph's {dateTime, timeZone}: UTC, without the offset.
  static Map<String, String> _at(DateTime t) => {
    'dateTime': t.toUtc().toIso8601String().replaceAll('Z', ''),
    'timeZone': 'UTC',
  };

  /// A dateTime Graph sent in UTC ("2026-12-10T15:00:00.0000000").
  static DateTime _utc(Object? m) =>
      DateTime.parse('${(m! as Map)['dateTime']}Z');

  @override
  Future<(Map<String, Object?>, Uri?)> create(
    EmailAccount a,
    EventDraft e,
    String key,
  ) async {
    final r = await _call(a, 'POST', '/events', {
      'subject': e.title,
      'start': _at(e.start),
      'end': _at(e.end),
      if (e.attendees.isNotEmpty)
        'attendees': [
          for (final p in e.attendees)
            {
              'emailAddress': {'address': p},
              'type': 'required',
            },
        ],
      if (e.location.isNotEmpty) 'location': {'displayName': e.location},
      if (e.notes.isNotEmpty)
        'body': {'contentType': 'text', 'content': e.notes},
      'transactionId': key,
    });
    if (r.statusCode != 201 && r.statusCode != 200) {
      throw httpFailure('Outlook calendar', r.statusCode, r.body);
    }
    final j = _json(r.body);
    return (
      <String, Object?>{'provider': 'outlook', 'event_id': j['id']},
      Uri.tryParse('${j['webLink'] ?? ''}'),
    );
  }

  @override
  Future<void> delete(
    EmailAccount a,
    Map<String, Object?> result, {
    required bool invited,
  }) async {
    final id = '${result['event_id']}';
    // Cancelling tells the people invited; deleting doesn't.
    final r = invited
        ? await _call(a, 'POST', '/events/$id/cancel', {'comment': ''})
        : await _call(a, 'DELETE', '/events/$id');
    if (r.statusCode != 202 && r.statusCode != 204 && r.statusCode != 404) {
      throw httpFailure('Outlook calendar', r.statusCode, r.body);
    }
  }

  @override
  Future<List<Busy>> busy(EmailAccount a, DateTime from, DateTime to) async {
    final r = await _call(a, 'POST', '/calendar/getSchedule', {
      'schedules': [a.address],
      'startTime': _at(from),
      'endTime': _at(to),
      'availabilityViewInterval': 30,
    });
    if (r.statusCode != 200) {
      throw httpFailure('Outlook calendar', r.statusCode, r.body);
    }
    final value = _json(r.body)['value'] as List<Object?>? ?? const [];
    final items = value.isEmpty
        ? const <Object?>[]
        : ((value.first! as Map)['scheduleItems'] as List<Object?>? ??
              const []);
    return [
      for (final i in items.cast<Map<String, Object?>>())
        if (i['status'] != 'free')
          (start: _utc(i['start']), end: _utc(i['end'])),
    ];
  }
}
