// Calendar and tasks (stage 4 PR 6), with no network: Google Calendar,
// Google Tasks and Microsoft Graph mocked; the email accounts' sign-in, with
// and without the permissions they need; the editors with the real pickers.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:micnote/actions/action.dart';
import 'package:micnote/actions/connector.dart';
import 'package:micnote/connectors/calendar/api.dart';
import 'package:micnote/connectors/calendar/calendar_connector.dart';
import 'package:micnote/connectors/calendar/calendar_editor.dart';
import 'package:micnote/connectors/credentials.dart';
import 'package:micnote/connectors/email/accounts.dart';
import 'package:micnote/connectors/email/contacts.dart';
import 'package:micnote/connectors/email/senders.dart';
import 'package:micnote/connectors/oauth.dart';
import 'package:micnote/connectors/providers.dart';
import 'package:micnote/connectors/tasks/api.dart';
import 'package:micnote/connectors/tasks/tasks_connector.dart';
import 'package:micnote/connectors/tasks/tasks_editor.dart';
import 'package:micnote/connectors/when.dart';
import 'package:micnote/features/settings/email_accounts_section.dart';
import 'package:micnote/state/providers.dart';

import 'a11y.dart';

import 'email_test.dart' show SettingsCore, hit, idToken;

/// Google, Microsoft and the token endpoint, by "METHOD host/path".
class Api {
  final requests = <http.Request>[];
  final routes = <String, http.Response Function(http.Request)>{};

  late final client = MockClient((r) async {
    requests.add(r);
    final f = routes[_route(r)];
    return f == null
        ? http.Response('{"error":{"message":"no route"}}', 404)
        : f(r);
  });

  static String _route(http.Request r) =>
      '${r.method} ${r.url.host}${r.url.path}';

  void on(String route, Object? body, [int status = 200]) =>
      routes[route] = (_) =>
          http.Response(body is String ? body : jsonEncode(body), status);

  http.Request last(String route) =>
      requests.lastWhere((r) => _route(r) == route);

  Map<String, Object?> body(String route) =>
      jsonDecode(last(route).body) as Map<String, Object?>;

  int count(String route) => requests.where((r) => _route(r) == route).length;
}

final googleP = OAuthProvider(
  name: 'Google',
  authorizeUrl: Uri.parse('https://auth.example/authorize'),
  tokenUrl: Uri.parse('https://auth.example/token'),
  clientId: 'cid',
  scopes: const ['openid', 'email'],
);

final microsoftP = OAuthProvider(
  name: 'Microsoft',
  authorizeUrl: Uri.parse('https://login.example/authorize'),
  tokenUrl: Uri.parse('https://login.example/token'),
  clientId: 'mid',
  scopes: const ['openid', 'email'],
);

const allGoogle = [
  ...OAuthProvider.googleCalendarScopes,
  ...OAuthProvider.googleTasksScopes,
];
const allMicrosoft = [
  ...OAuthProvider.microsoftCalendarScopes,
  ...OAuthProvider.microsoftTasksScopes,
];

const gmail = EmailAccount(
  provider: EmailProvider.gmail,
  address: 'me@gmail.example',
  label: 'Home',
);
const outlook = EmailAccount(
  provider: EmailProvider.outlook,
  address: 'me@work.example',
);
const imap = EmailAccount(
  provider: EmailProvider.imap,
  address: 'me@imap.example',
);

/// Saved tokens that don't expire, allowing `scopes` (null: not said).
String tokens([List<String>? scopes]) => jsonEncode(
  OAuthTokens(
    access: 'at',
    refresh: 'rt',
    expiresAt: DateTime(2100),
    scopes: scopes?.toSet(),
  ).toJson(),
);

class Fixture {
  Fixture() {
    accounts = EmailAccounts(
      core: core,
      credentials: creds,
      oauth: OAuthClient(api.client),
      google: googleP,
      microsoft: microsoftP,
    );
  }

  final api = Api();
  final core = SettingsCore();
  final creds = MemoryCredentialStore();
  late final EmailAccounts accounts;

  Future<void> add(EmailAccount a, [List<String>? scopes]) =>
      accounts.add(a, a.provider == EmailProvider.imap ? 'pw' : tokens(scopes));

  late final calendars = {
    EmailProvider.gmail: GoogleCalendar(api.client, accounts),
    EmailProvider.outlook: GraphCalendar(api.client, accounts),
  };

  late final taskServices = {
    EmailProvider.gmail: GoogleTasks(
      api.client,
      accounts,
      now: () => DateTime.utc(2026, 12, 10, 12),
    ),
    EmailProvider.outlook: GraphTasks(api.client, accounts),
  };

  late final calendar = CalendarConnector(
    accounts: accounts,
    contacts: ContactSearch(api.client, accounts),
    services: calendars,
    now: () => DateTime.utc(2026, 12, 10, 12),
  );

  late final tasks = TasksConnector(accounts: accounts, services: taskServices);
}

ActionView action(
  String connector,
  String type,
  Map<String, Object?> params, {
  List<String> missing = const [],
}) => ActionView({
  'id': 1,
  'item': 1,
  'recording': 1,
  'connector': connector,
  'type': type,
  'state': 'editing',
  'revision': 1,
  'idempotency_key': '0193A1B2-c3d4-7e5f-8a9b-0c1d2e3f4a5b',
  'draft': {'params': params, 'missing_fields': missing},
});

ActionView event(Map<String, Object?> p, {List<String> missing = const []}) =>
    action('calendar', 'create_event', p, missing: missing);
ActionView reminder(
  Map<String, Object?> p, {
  List<String> missing = const [],
}) => action('tasks', 'create_reminder', p, missing: missing);

const goodEvent = {
  'title': 'Budget review',
  'start': '2026-12-11T15:00:00Z',
  'end': '2026-12-11T16:00:00Z',
  'attendees': ['jeff@example.com'],
  'location': 'Room 4',
  'notes': 'Bring numbers.',
};

const gCal = 'www.googleapis.com/calendar/v3/calendars/primary/events';
const gEvent = '$gCal/mn0193a1b2c3d47e5f8a9b0c1d2e3f4a5b';
const gFree = 'www.googleapis.com/calendar/v3/freeBusy';
const msEvents = 'graph.microsoft.com/v1.0/me/events';
const msSchedule = 'graph.microsoft.com/v1.0/me/calendar/getSchedule';
const gLists = 'tasks.googleapis.com/tasks/v1/users/@me/lists';
const gTasks = 'tasks.googleapis.com/tasks/v1/lists/L1/tasks';
const msLists = 'graph.microsoft.com/v1.0/me/todo/lists';
const msTasks = '$msLists/D1/tasks';

Widget host(Widget child) => MaterialApp(
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

Future<void> pickOk(WidgetTester tester) async {
  // The date picker, then the time picker: each as it is.
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();
}

/// Lets real I/O (the loopback sign-in) run between frames.
Future<void> realIo(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

void main() {
  group('when', () {
    test('RFC 3339 with the offset, either side of UTC', () {
      final wall = DateTime.utc(2026, 1, 2, 3, 4);
      expect(
        rfc3339At(wall, const Duration(hours: -5)),
        '2026-01-02T03:04:00-05:00',
      );
      expect(
        rfc3339At(wall, const Duration(hours: 5, minutes: 30)),
        '2026-01-02T03:04:00+05:30',
      );
      // Local: the same instant, whatever this machine's zone.
      final t = DateTime.utc(2026, 12, 10, 15, 30);
      expect(DateTime.parse(rfc3339Local(t)), t);
    });

    test('reads a draft\'s time, or nothing', () {
      expect(parseWhen(null), isNull);
      expect(parseWhen(''), isNull);
      expect(parseWhen(3), isNull);
      expect(parseWhen('soon'), isNull);
      expect(
        parseWhen('2026-12-10T10:00:00-05:00'),
        DateTime.utc(2026, 12, 10, 15),
      );
      final l = DateTime(2026, 12, 10, 9, 5);
      expect(whenLabel(l), 'Thu 10 Dec 2026, 09:05');
    });

    testWidgets('picks a date then a time; cancelling keeps it', (
      tester,
    ) async {
      DateTime? got;
      var calls = 0;
      DateTime? value = DateTime(2026, 12, 10, 9);
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) => WhenField(
              label: 'Due',
              value: value,
              clearable: true,
              onChanged: (t) => setState(() {
                calls++;
                got = t;
                value = t;
              }),
            ),
          ),
        ),
      );
      expect(find.text('Thu 10 Dec 2026, 09:00'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      await tester.tap(find.text('15'));
      await pickOk(tester);
      expect(got, DateTime(2026, 12, 15, 9));
      // Cancelled at the date, then at the time: nothing.
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, 1);
      await tester.tap(find.byTooltip('Clear Due'));
      await tester.pumpAndSettle();
      expect(got, isNull);
      expect(find.text('Choose…'), findsOneWidget);
      // Empty: today, as a start.
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      await pickOk(tester);
      expect(got, isNotNull);
    });

    testWidgets('a date picked after the field went is dropped', (
      tester,
    ) async {
      final shown = ValueNotifier(true);
      var calls = 0;
      await tester.pumpWidget(
        host(
          ValueListenableBuilder(
            valueListenable: shown,
            builder: (_, on, _) => on
                ? WhenField(
                    label: 'Starts',
                    value: DateTime(2026, 12, 10, 9),
                    onChanged: (_) => calls++,
                  )
                : const Text('gone'),
          ),
        ),
      );
      expect(find.byTooltip('Clear Starts'), findsNothing);
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      shown.value = false;
      await tester.pump();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Select time'), findsNothing);
      expect(calls, 0);
    });
  });

  group('OAuth scopes', () {
    test('kept with the tokens, and through a refresh', () async {
      expect(OAuthTokens.scopesFrom(null), isNull);
      expect(OAuthTokens.scopesFrom('a  b'), {'a', 'b'});
      final t = OAuthTokens.fromJson(
        jsonDecode(tokens(['x', 'y'])) as Map<String, Object?>,
      );
      expect(t.scopes, {'x', 'y'});
      expect(
        OAuthTokens.fromJson(jsonDecode(tokens()) as Map<String, Object?>)
            .scopes,
        isNull,
      );
      final api = Api()
        ..on('POST auth.example/token', {
          'access_token': 'a2',
          'expires_in': 60,
        });
      final oauth = OAuthClient(api.client);
      expect((await oauth.refresh(googleP, t)).scopes, {'x', 'y'});
      api.on('POST auth.example/token', {'access_token': 'a3', 'scope': 'z'});
      expect((await oauth.refresh(googleP, t)).scopes, {'z'});
    });

    test('compared by name, with or without the resource', () {
      expect(hasScope({'Calendars.ReadWrite'}, 'calendars.readwrite'), isTrue);
      expect(
        hasScope({
          'https://graph.microsoft.com/Tasks.ReadWrite',
        }, 'Tasks.ReadWrite'),
        isTrue,
      );
      expect(hasScope({'Tasks.Read'}, 'Tasks.ReadWrite'), isFalse);
    });
  });

  group('accounts for calendar and tasks', () {
    late Fixture f;
    setUp(() => f = Fixture());

    test('what each kind needs', () {
      expect(
        EmailAccounts.scopesFor(EmailProvider.gmail, AccountUse.calendar),
        OAuthProvider.googleCalendarScopes,
      );
      expect(
        EmailAccounts.scopesFor(EmailProvider.gmail, AccountUse.tasks),
        OAuthProvider.googleTasksScopes,
      );
      expect(
        EmailAccounts.scopesFor(EmailProvider.outlook, AccountUse.calendar),
        OAuthProvider.microsoftCalendarScopes,
      );
      expect(
        EmailAccounts.scopesFor(EmailProvider.outlook, AccountUse.tasks),
        OAuthProvider.microsoftTasksScopes,
      );
      expect(
        EmailAccounts.scopesFor(EmailProvider.imap, AccountUse.tasks),
        isEmpty,
      );
    });

    test('allowed only with every permission granted', () async {
      expect(await f.accounts.allows(gmail, AccountUse.calendar), isFalse);
      await f.add(gmail);
      expect(await f.accounts.allows(gmail, AccountUse.calendar), isFalse);
      expect(await f.accounts.missingUses(gmail), AccountUse.values);
      await f.add(gmail, OAuthProvider.googleCalendarScopes.sublist(1));
      expect(await f.accounts.allows(gmail, AccountUse.calendar), isFalse);
      await f.add(gmail, allGoogle);
      expect(await f.accounts.allows(gmail, AccountUse.calendar), isTrue);
      expect(await f.accounts.missingUses(gmail), isEmpty);
      await f.add(imap);
      expect(await f.accounts.allows(imap, AccountUse.calendar), isFalse);
      expect(await f.accounts.missingUses(imap), isEmpty);
      expect(await f.accounts.usableFor(AccountUse.tasks), [
        isA<EmailAccount>().having((a) => a.id, 'id', gmail.id),
      ]);
    });

    test('picks the account asked for, or the first that can', () async {
      Future<String?> why([String? id]) async =>
          (await f.accounts.pick(AccountUse.calendar, id)).$2;
      expect(await why(), contains('Connect a Google or Microsoft'));
      await f.add(imap);
      expect(await why(), contains('Connect a Google or Microsoft'));
      await f.add(outlook);
      expect(
        await why(),
        'Reconnect me@work.example in Settings to allow '
        'its calendar.',
      );
      expect(await why('nobody@x.example'), "That account isn't connected.");
      expect(await why(imap.id), contains('has no calendar'));
      expect(await why(outlook.id), contains('Reconnect me@work.example'));
      await f.add(gmail, allGoogle);
      expect(
        (await f.accounts.pick(AccountUse.calendar, null)).$1?.id,
        gmail.id,
      );
      expect((await f.accounts.pick(AccountUse.calendar, '')).$1?.id, gmail.id);
      expect(
        (await f.accounts.pick(AccountUse.calendar, gmail.id)).$1?.id,
        gmail.id,
      );
    });

    test('reconnecting signs in as the same address, keeping it', () async {
      await f.add(gmail);
      final custom = gmail.copyWith(signature: 'Me');
      await f.accounts.update(custom);
      Future<void> browser(Uri url) async {
        final q = url.queryParameters;
        final back = Uri.parse(q['redirect_uri']!)
            .replace(queryParameters: {'code': 'c', 'state': q['state']});
        await hit(back);
      }

      f.api.on('POST auth.example/token', {
        'access_token': 'new',
        'scope': allGoogle.join(' '),
        'id_token': idToken({'email': 'ME@gmail.example'}),
      });
      await f.accounts.reconnect(custom, browser);
      expect(await f.accounts.missingUses(gmail), isEmpty);
      expect((await f.accounts.find(gmail.id))!.signature, 'Me');
      f.api.on('POST auth.example/token', {
        'access_token': 'other',
        'id_token': idToken({'email': 'else@gmail.example'}),
      });
      await expectLater(
        f.accounts.reconnect(custom, browser),
        throwsA(
          isA<OAuthFailed>().having(
            (e) => '$e',
            'message',
            contains('That was else@gmail.example, not me@gmail.example'),
          ),
        ),
      );
      f.api.on('POST auth.example/token', {'access_token': 'anon'});
      await expectLater(
        f.accounts.reconnect(custom, browser),
        throwsA(
          isA<OAuthFailed>().having(
            (e) => '$e',
            'message',
            contains('That was another account'),
          ),
        ),
      );
    });
  });

  group('Google Calendar', () {
    late Fixture f;
    late GoogleCalendar g;
    setUp(() async {
      f = Fixture();
      g = f.calendars[EmailProvider.gmail]! as GoogleCalendar;
      await f.add(gmail, allGoogle);
    });

    final draft = EventDraft(
      title: 'T',
      start: DateTime.utc(2026, 12, 11, 15),
      end: DateTime.utc(2026, 12, 11, 16),
    );

    test('the event id is base32hex', () {
      expect(googleEventId('AB-cd-0z'), 'mnabcd0');
    });

    test('makes an event; invitations only when people are asked', () async {
      f.api.on('POST $gCal', {
        'id': 'e1',
        'htmlLink': 'https://calendar.google.com/e1',
      });
      final (r, url) = await g.create(
        gmail,
        EventDraft(
          title: 'T',
          start: DateTime.utc(2026, 12, 11, 15),
          end: DateTime.utc(2026, 12, 11, 16),
          attendees: const ['a@example.com'],
          location: 'Here',
          notes: 'N',
        ),
        'k-1',
      );
      expect(r, {'provider': 'gmail', 'event_id': 'e1'});
      expect(url.toString(), 'https://calendar.google.com/e1');
      final req = f.api.last('POST $gCal');
      expect(req.url.queryParameters['sendUpdates'], 'all');
      expect(req.headers['authorization'], 'Bearer at');
      expect(f.api.body('POST $gCal'), {
        'id': 'mnk1',
        'summary': 'T',
        'start': {'dateTime': '2026-12-11T15:00:00.000Z'},
        'end': {'dateTime': '2026-12-11T16:00:00.000Z'},
        'attendees': [
          {'email': 'a@example.com'},
        ],
        'location': 'Here',
        'description': 'N',
      });
      f.api.on('POST $gCal', {'id': 'e2'});
      final (r2, url2) = await g.create(gmail, draft, 'k');
      expect(r2['event_id'], 'e2');
      expect(url2.toString(), '');
      expect(
        f.api.last('POST $gCal').url.queryParameters['sendUpdates'],
        'none',
      );
      expect(f.api.body('POST $gCal').keys, ['id', 'summary', 'start', 'end']);
    });

    test('a second run finds the first one\'s', () async {
      f.api
        ..on('POST $gCal', {
          'error': {'message': 'duplicate'},
        }, 409)
        ..on('GET $gCal/mnk', {'id': 'mnk', 'htmlLink': 'https://g/e'});
      final (r, _) = await g.create(gmail, draft, 'k');
      expect(r, {'provider': 'gmail', 'event_id': 'mnk', 'already_done': true});
      f.api.on('GET $gCal/mnk', 'down', 503);
      await expectLater(
        g.create(gmail, draft, 'k'),
        throwsA(isA<RetryableError>()),
      );
    });

    test('refused, or down', () async {
      f.api.on('POST $gCal', {
        'error': {'message': 'bad time'},
      }, 400);
      await expectLater(
        g.create(gmail, draft, 'k'),
        throwsA(
          isA<ServiceRefused>().having((e) => '$e', 'm', contains('bad time')),
        ),
      );
    });

    test('deleted, telling those invited', () async {
      f.api.on('DELETE $gCal/e1', '', 204);
      await g.delete(gmail, {'event_id': 'e1'}, invited: true);
      expect(
        f.api.last('DELETE $gCal/e1').url.queryParameters['sendUpdates'],
        'all',
      );
      f.api.on('DELETE $gCal/e1', '', 410);
      await g.delete(gmail, {'event_id': 'e1'}, invited: false);
      expect(
        f.api.last('DELETE $gCal/e1').url.queryParameters['sendUpdates'],
        'none',
      );
      f.api.on('DELETE $gCal/e1', '', 500);
      await expectLater(
        g.delete(gmail, {'event_id': 'e1'}, invited: false),
        throwsA(isA<RetryableError>()),
      );
    });

    test('when you\'re busy', () async {
      f.api.on('POST $gFree', {
        'calendars': {
          'primary': {
            'busy': [
              {'start': '2026-12-11T15:00:00Z', 'end': '2026-12-11T16:00:00Z'},
            ],
          },
        },
      });
      final from = DateTime.utc(2026, 12, 10);
      final busy = await g.busy(gmail, from, from.add(const Duration(days: 2)));
      expect(busy.single.start, DateTime.utc(2026, 12, 11, 15));
      expect(busy.single.end, DateTime.utc(2026, 12, 11, 16));
      expect(f.api.body('POST $gFree')['timeMin'], '2026-12-10T00:00:00.000Z');
      f.api.on('POST $gFree', {'calendars': {}});
      expect(await g.busy(gmail, from, from), isEmpty);
      f.api.on('POST $gFree', {
        'calendars': {'primary': {}},
      });
      expect(await g.busy(gmail, from, from), isEmpty);
      f.api.on('POST $gFree', {}, 403);
      await expectLater(
        g.busy(gmail, from, from),
        throwsA(isA<ServiceRefused>()),
      );
    });
  });

  group('Outlook calendar', () {
    late Fixture f;
    late GraphCalendar g;
    setUp(() async {
      f = Fixture();
      g = f.calendars[EmailProvider.outlook]! as GraphCalendar;
      await f.add(outlook, allMicrosoft);
    });

    test('makes an event, once per key', () async {
      f.api.on('POST $msEvents', {'id': 'o1', 'webLink': 'https://o/1'}, 201);
      final (r, url) = await g.create(
        outlook,
        EventDraft(
          title: 'T',
          start: DateTime.parse('2026-12-11T10:00:00-05:00'),
          end: DateTime.utc(2026, 12, 11, 16),
          attendees: const ['a@example.com'],
          location: 'Here',
          notes: 'N',
        ),
        'k',
      );
      expect(r, {'provider': 'outlook', 'event_id': 'o1'});
      expect(url.toString(), 'https://o/1');
      final req = f.api.last('POST $msEvents');
      expect(req.headers['prefer'], 'outlook.timezone="UTC"');
      expect(f.api.body('POST $msEvents'), {
        'subject': 'T',
        'start': {'dateTime': '2026-12-11T15:00:00.000', 'timeZone': 'UTC'},
        'end': {'dateTime': '2026-12-11T16:00:00.000', 'timeZone': 'UTC'},
        'attendees': [
          {
            'emailAddress': {'address': 'a@example.com'},
            'type': 'required',
          },
        ],
        'location': {'displayName': 'Here'},
        'body': {'contentType': 'text', 'content': 'N'},
        'transactionId': 'k',
      });
      // Graph returns the first one again for a repeat.
      f.api.on('POST $msEvents', {'id': 'o1'});
      final (r2, url2) = await g.create(
        outlook,
        EventDraft(
          title: 'T',
          start: DateTime.utc(2026),
          end: DateTime.utc(2026, 1, 2),
        ),
        'k',
      );
      expect(r2['event_id'], 'o1');
      expect(url2.toString(), '');
      expect(f.api.body('POST $msEvents').keys, [
        'subject',
        'start',
        'end',
        'transactionId',
      ]);
      f.api.on('POST $msEvents', {}, 429);
      await expectLater(
        g.create(
          outlook,
          EventDraft(
            title: 'T',
            start: DateTime.utc(2026),
            end: DateTime.utc(2026, 1, 2),
          ),
          'k',
        ),
        throwsA(isA<RetryableError>()),
      );
    });

    test('cancelled for those invited, deleted otherwise', () async {
      f.api
        ..on('POST $msEvents/o1/cancel', '', 202)
        ..on('DELETE $msEvents/o1', '', 204);
      await g.delete(outlook, {'event_id': 'o1'}, invited: true);
      await g.delete(outlook, {'event_id': 'o1'}, invited: false);
      expect(f.api.count('POST $msEvents/o1/cancel'), 1);
      expect(f.api.count('DELETE $msEvents/o1'), 1);
      f.api.on('DELETE $msEvents/o1', '', 404);
      await g.delete(outlook, {'event_id': 'o1'}, invited: false);
      f.api.on('DELETE $msEvents/o1', '', 403);
      await expectLater(
        g.delete(outlook, {'event_id': 'o1'}, invited: false),
        throwsA(isA<ServiceRefused>()),
      );
    });

    test('when you\'re busy, free time left out', () async {
      f.api.on('POST $msSchedule', {
        'value': [
          {
            'scheduleItems': [
              {
                'status': 'busy',
                'start': {'dateTime': '2026-12-11T15:00:00.0000000'},
                'end': {'dateTime': '2026-12-11T16:30:00.0000000'},
              },
              {
                'status': 'free',
                'start': {'dateTime': '2026-12-11T17:00:00.0000000'},
                'end': {'dateTime': '2026-12-11T18:00:00.0000000'},
              },
            ],
          },
        ],
      });
      final from = DateTime.utc(2026, 12, 10);
      final busy = await g.busy(outlook, from, from);
      expect(busy.single.start, DateTime.utc(2026, 12, 11, 15));
      expect(busy.single.end, DateTime.utc(2026, 12, 11, 16, 30));
      expect(f.api.body('POST $msSchedule')['schedules'], [outlook.address]);
      f.api.on('POST $msSchedule', {'value': []});
      expect(await g.busy(outlook, from, from), isEmpty);
      f.api.on('POST $msSchedule', {
        'value': [{}],
      });
      expect(await g.busy(outlook, from, from), isEmpty);
      f.api.on('POST $msSchedule', {}, 500);
      await expectLater(
        g.busy(outlook, from, from),
        throwsA(isA<RetryableError>()),
      );
    });
  });

  group('calendar connector', () {
    late Fixture f;
    setUp(() => f = Fixture());

    test('what it is', () {
      expect(f.calendar.id, 'calendar');
      expect(f.calendar.definition, isNull);
      expect(f.calendar.sendWindow('create_event'), isNull);
      expect(f.calendar.canUndo('create_event'), isTrue);
      expect(
        f.calendar.editor(event(goodEvent), (_) {}),
        isA<CalendarEditor>(),
      );
    });

    test('tells the planner when you\'re busy', () async {
      final busy = f.calendar.fetchers['calendar.free_busy']!;
      expect(await busy({}), isEmpty);
      await f.add(gmail, allGoogle);
      f.api.on('POST $gFree', {
        'calendars': {
          'primary': {
            'busy': [
              {'start': '2026-12-11T15:00:00Z', 'end': '2026-12-11T16:00:00Z'},
            ],
          },
        },
      });
      final got = (await busy({}))! as List;
      expect(
        DateTime.parse((got.single as Map)['start'] as String),
        DateTime.utc(2026, 12, 11, 15),
      );
      expect(f.api.body('POST $gFree')['timeMax'], '2026-12-24T12:00:00.000Z');
    });

    test('checks each field', () async {
      String msgs(List<FieldError> e) =>
          [for (final x in e) '${x.field}: ${x.message}'].join('\n');
      expect(
        msgs(
          await f.calendar.validate(
            event({
              'start': '2026-12-11T16:00:00Z',
              'end': '2026-12-11T15:00:00Z',
              'attendees': ['jeff', ''],
            }),
          ),
        ),
        'account_id: Connect a Google or Microsoft account in Settings.\n'
        'title: Add a title.\n'
        'end: The end must be after the start.\n'
        'attendees: "jeff" isn\'t an email address.',
      );
      expect(
        msgs(await f.calendar.validate(event({'title': 'x', 'attendees': 3}))),
        contains('start: Set the start.\nend: Set the end.'),
      );
      await f.add(gmail, allGoogle);
      expect(await f.calendar.validate(event(goodEvent)), isEmpty);
    });

    testWidgets('the confirm sheet says who is invited', (tester) async {
      await f.add(gmail, allGoogle);
      final p = await f.calendar.preview(event(goodEvent));
      expect(
        p.headline,
        'Add "Budget review" to the calendar of me@gmail.example',
      );
      expect(p.warnings, ['Invitations are emailed to jeff@example.com.']);
      await tester.pumpWidget(host(p.body));
      expect(find.textContaining('When: '), findsOneWidget);
      expect(find.text('Where: Room 4'), findsOneWidget);
      expect(find.text('Invited: jeff@example.com'), findsOneWidget);
      expect(find.text('Bring numbers.'), findsOneWidget);
      await checkAccessibility(tester);
      final bare = await f.calendar.preview(
        event({'title': 'x', 'account_id': 'nobody@x.example'}),
      );
      expect(bare.headline, contains('(no account)'));
      expect(bare.warnings, isEmpty);
      await tester.pumpWidget(host(bare.body));
      expect(find.textContaining('When'), findsNothing);
      expect(find.byType(Divider), findsNothing);
    });

    test('runs, and undoes', () async {
      await expectLater(
        f.calendar.execute(event(goodEvent)),
        throwsA(isA<ServiceRefused>()),
      );
      await f.add(outlook, allMicrosoft);
      f.api
        ..on('POST $msEvents', {'id': 'o1', 'webLink': 'https://o/1'}, 201)
        ..on('POST $msEvents/o1/cancel', '', 202)
        ..on('DELETE $msEvents/o1', '', 204);
      final r = await f.calendar.execute(event(goodEvent), retry: true);
      expect(r.result, {
        'provider': 'outlook',
        'event_id': 'o1',
        'account_id': outlook.id,
        'invited': true,
      });
      expect(r.url.toString(), 'https://o/1');
      expect(
        f.api.body('POST $msEvents')['transactionId'],
        '0193A1B2-c3d4-7e5f-8a9b-0c1d2e3f4a5b',
      );
      await f.calendar.undo(event(goodEvent), r.result);
      expect(f.api.count('POST $msEvents/o1/cancel'), 1);
      await f.calendar.undo(event(goodEvent), {...r.result, 'invited': false});
      expect(f.api.count('DELETE $msEvents/o1'), 1);
      await expectLater(
        f.calendar.undo(event(goodEvent), {'account_id': 'gone@x.example'}),
        throwsA(isA<StateError>()),
      );
    });

    testWidgets('the editor', (tester) async {
      await f.add(gmail, allGoogle);
      await f.add(outlook, allMicrosoft);
      Map<String, Object?>? saved;
      await tester.pumpWidget(
        host(
          CalendarEditor(
            action: event(
              {
                'title': '',
                'start': '2026-12-11T15:00:00Z',
                'end': '2026-12-11T15:00:00Z',
              },
              missing: ['title', 'attendees'],
            ),
            connector: f.calendar,
            onChanged: (p) => saved = p,
          ),
        ),
      );
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await tester.pumpAndSettle();
      await checkAccessibility(tester);
      expect(find.text('Still needed'), findsNWidgets(2));
      expect(find.text('Must be after the start'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Sync');
      await tester.enterText(find.widgetWithText(TextField, 'Where'), 'Zoom');
      await tester.enterText(find.widgetWithText(TextField, 'Notes'), 'Agenda');
      expect(saved, containsPair('title', 'Sync'));
      expect(saved, containsPair('location', 'Zoom'));
      expect(saved, containsPair('notes', 'Agenda'));
      // The account.
      await tester.tap(find.text('Home: me@gmail.example'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(outlook.address).last);
      await tester.pumpAndSettle();
      expect(saved, containsPair('account_id', outlook.id));
      // Someone invited.
      await tester.enterText(
        find.widgetWithText(TextField, 'Invite'),
        'ann@example.com',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(saved?['attendees'], ['ann@example.com']);
      // A new start keeps the length: an hour when there's none.
      await tester.tap(find.byIcon(Icons.event).first);
      await tester.pumpAndSettle();
      await pickOk(tester);
      final start = parseWhen(saved!['start'])!;
      expect(parseWhen(saved!['end'])!.difference(start).inMinutes, 60);
      expect(find.text('Must be after the start'), findsNothing);
      // An end of its own, then a later start: the length follows.
      await tester.tap(find.byIcon(Icons.event).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('20'));
      await pickOk(tester);
      final length = parseWhen(saved!['end'])!
          .difference(parseWhen(saved!['start'])!);
      await tester.tap(find.byIcon(Icons.event).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('12'));
      await pickOk(tester);
      expect(
        parseWhen(saved!['end'])!.difference(parseWhen(saved!['start'])!),
        length,
      );
    });

    testWidgets('the editor: a start when there was only an end', (
      tester,
    ) async {
      await f.add(gmail, allGoogle);
      Map<String, Object?>? saved;
      await tester.pumpWidget(
        host(
          CalendarEditor(
            action: event({'end': '2026-12-11T15:00:00Z'}, missing: ['start']),
            connector: f.calendar,
            onChanged: (p) => saved = p,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Still needed'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.event).first);
      await tester.pumpAndSettle();
      await pickOk(tester);
      expect(saved?['end'], '2026-12-11T15:00:00Z');
      // No account allows it: said, in place of the picker.
      final g = Fixture();
      await g.add(gmail);
      await tester.pumpWidget(
        host(
          CalendarEditor(
            key: const ValueKey(2),
            action: event({}),
            connector: g.calendar,
            onChanged: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('No account allows its calendar'),
        findsOneWidget,
      );
    });
  });

  group('Google Tasks', () {
    late Fixture f;
    late GoogleTasks g;
    setUp(() async {
      f = Fixture();
      g = f.taskServices[EmailProvider.gmail]! as GoogleTasks;
      await f.add(gmail, allGoogle);
    });

    test('lists: the first is the default', () async {
      expect(g.dateOnly, isTrue);
      f.api.on('GET $gLists', {
        'items': [
          {'id': 'L1', 'title': 'My Tasks'},
          {'id': 'L2', 'title': 'Shop'},
        ],
      });
      final lists = await g.lists(gmail);
      expect(
        [for (final l in lists) (l.id, l.name, l.isDefault)],
        [('L1', 'My Tasks', true), ('L2', 'Shop', false)],
      );
      f.api.on('GET $gLists', {});
      expect(await g.lists(gmail), isEmpty);
      f.api.on('GET $gLists', {}, 401);
      await expectLater(g.lists(gmail), throwsA(isA<Exception>()));
    });

    test('makes a task: the due day only', () async {
      f.api.on('POST $gTasks', {'id': 't1'});
      final due = DateTime(2026, 12, 12, 17, 30);
      expect(
        await g.create(
          gmail,
          'L1',
          TaskDraft(title: 'Milk', due: due, notes: '2 litres'),
          'k',
        ),
        {'provider': 'gmail', 'list_id': 'L1', 'task_id': 't1'},
      );
      expect(f.api.body('POST $gTasks'), {
        'title': 'Milk',
        'notes': '2 litres',
        'due': '2026-12-12T00:00:00.000Z',
      });
      await g.create(gmail, 'L1', const TaskDraft(title: 'Eggs'), 'k');
      expect(f.api.body('POST $gTasks'), {'title': 'Eggs'});
    });

    test('a retry finds a task like it from the last day', () async {
      f.api.on('GET $gTasks', {
        'items': [
          {'id': 't0', 'title': 'Milk', 'notes': 'other'},
          {'id': 't1', 'title': 'Milk'},
        ],
      });
      expect(await g.find(gmail, 'L1', const TaskDraft(title: 'Milk'), 'k'), {
        'provider': 'gmail',
        'list_id': 'L1',
        'task_id': 't1',
      });
      expect(
        f.api.last('GET $gTasks').url.queryParameters['updatedMin'],
        '2026-12-09T12:00:00.000Z',
      );
      expect(
        await g.find(gmail, 'L1', const TaskDraft(title: 'Bread'), 'k'),
        isNull,
      );
      f.api.on('GET $gTasks', {});
      expect(
        await g.find(gmail, 'L1', const TaskDraft(title: 'Milk'), 'k'),
        isNull,
      );
    });

    test('deleted', () async {
      f.api.on('DELETE $gTasks/t1', '', 204);
      await g.delete(gmail, {'list_id': 'L1', 'task_id': 't1'});
      f.api.on('DELETE $gTasks/t1', '', 404);
      await g.delete(gmail, {'list_id': 'L1', 'task_id': 't1'});
      f.api.on('DELETE $gTasks/t1', '', 500);
      await expectLater(
        g.delete(gmail, {'list_id': 'L1', 'task_id': 't1'}),
        throwsA(isA<RetryableError>()),
      );
    });
  });

  group('Microsoft To Do', () {
    late Fixture f;
    late GraphTasks g;
    setUp(() async {
      f = Fixture();
      g = f.taskServices[EmailProvider.outlook]! as GraphTasks;
      await f.add(outlook, allMicrosoft);
    });

    test('lists: the well-known default', () async {
      expect(g.dateOnly, isFalse);
      f.api.on('GET $msLists', {
        'value': [
          {'id': 'D2', 'displayName': 'Shop'},
          {
            'id': 'D1',
            'displayName': 'Tasks',
            'wellknownListName': 'defaultList',
          },
        ],
      });
      final lists = await g.lists(outlook);
      expect(
        [for (final l in lists) (l.id, l.isDefault)],
        [('D2', false), ('D1', true)],
      );
      f.api.on('GET $msLists', {});
      expect(await g.lists(outlook), isEmpty);
      f.api.on('GET $msLists', {}, 400);
      await expectLater(g.lists(outlook), throwsA(isA<ServiceRefused>()));
    });

    test('makes a task linked to the key, reminding at its time', () async {
      f.api.on('POST $msTasks', {'id': 'x1'}, 201);
      expect(
        await g.create(
          outlook,
          'D1',
          TaskDraft(
            title: 'Call',
            due: DateTime.utc(2026, 12, 12, 17, 30),
            notes: 'Re: budget',
          ),
          'k',
        ),
        {'provider': 'outlook', 'list_id': 'D1', 'task_id': 'x1'},
      );
      final at = {'dateTime': '2026-12-12T17:30:00.000', 'timeZone': 'UTC'};
      expect(f.api.body('POST $msTasks'), {
        'title': 'Call',
        'body': {'contentType': 'text', 'content': 'Re: budget'},
        'dueDateTime': at,
        'isReminderOn': true,
        'reminderDateTime': at,
        'linkedResources': [
          {
            'applicationName': 'Micnote',
            'displayName': 'Micnote',
            'externalId': 'k',
          },
        ],
      });
      await g.create(outlook, 'D1', const TaskDraft(title: 'Call'), 'k');
      expect(f.api.body('POST $msTasks').keys, ['title', 'linkedResources']);
    });

    test('a retry finds the one linked to the key', () async {
      f.api.on('GET $msTasks', {
        'value': [
          {'id': 'x0'},
          {
            'id': 'x1',
            'linkedResources': [
              {'externalId': 'k'},
            ],
          },
        ],
      });
      expect(await g.find(outlook, 'D1', const TaskDraft(title: 'Call'), 'k'), {
        'provider': 'outlook',
        'list_id': 'D1',
        'task_id': 'x1',
      });
      expect(
        f.api.last('GET $msTasks').url.queryParameters[r'$expand'],
        'linkedResources',
      );
      expect(
        await g.find(outlook, 'D1', const TaskDraft(title: 'Call'), 'k2'),
        isNull,
      );
      f.api.on('GET $msTasks', {});
      expect(
        await g.find(outlook, 'D1', const TaskDraft(title: 'Call'), 'k'),
        isNull,
      );
    });

    test('deleted', () async {
      f.api.on('DELETE $msTasks/x1', '', 204);
      await g.delete(outlook, {'list_id': 'D1', 'task_id': 'x1'});
      f.api.on('DELETE $msTasks/x1', '', 404);
      await g.delete(outlook, {'list_id': 'D1', 'task_id': 'x1'});
      f.api.on('DELETE $msTasks/x1', '', 409);
      await expectLater(
        g.delete(outlook, {'list_id': 'D1', 'task_id': 'x1'}),
        throwsA(isA<ServiceRefused>()),
      );
    });
  });

  group('tasks connector', () {
    late Fixture f;
    setUp(() => f = Fixture());

    void googleLists() => f.api.on('GET $gLists', {
      'items': [
        {'id': 'L1', 'title': 'My Tasks'},
        {'id': 'L2', 'title': 'Shop'},
      ],
    });

    test('what it is', () {
      expect(f.tasks.id, 'tasks');
      expect(f.tasks.definition, isNull);
      expect(f.tasks.fetchers, isEmpty);
      expect(f.tasks.sendWindow('create_reminder'), isNull);
      expect(f.tasks.canUndo('create_reminder'), isTrue);
      expect(f.tasks.editor(reminder({}), (_) {}), isA<TasksEditor>());
    });

    test('finds a list by name, or the default', () {
      const a = TaskList('a', 'Shop');
      const b = TaskList('b', 'Inbox', isDefault: true);
      expect(TasksConnector.listNamed([a, b], ''), b);
      expect(TasksConnector.listNamed([a], ''), a);
      expect(TasksConnector.listNamed([], ''), isNull);
      expect(TasksConnector.listNamed([a, b], 'shop'), a);
      expect(TasksConnector.listNamed([a, b], 'Work'), isNull);
    });

    test('lists: none without an account; [] when unreachable', () async {
      expect(await f.tasks.listsFor(null), isNull);
      await f.add(gmail, allGoogle);
      f.api.on('GET $gLists', {}, 500);
      expect(await f.tasks.listsFor(null), isEmpty);
      googleLists();
      expect((await f.tasks.listsFor(gmail.id))!.length, 2);
    });

    test('checks each field', () async {
      String msgs(List<FieldError> e) =>
          [for (final x in e) '${x.field}: ${x.message}'].join('\n');
      expect(
        msgs(await f.tasks.validate(reminder({'due': 'soon', 'list': 'X'}))),
        'account_id: Connect a Google or Microsoft account in Settings.\n'
        'title: Add a title.\n'
        'due: That isn\'t a date and time.',
      );
      await f.add(gmail, allGoogle);
      googleLists();
      expect(
        msgs(await f.tasks.validate(reminder({'title': 'Milk', 'list': 'X'}))),
        'list: There\'s no list called "X".',
      );
      expect(
        await f.tasks.validate(reminder({'title': 'Milk', 'list': 'shop'})),
        isEmpty,
      );
      // Unreachable: not a reason to stop it here.
      f.api.on('GET $gLists', {}, 503);
      expect(
        await f.tasks.validate(reminder({'title': 'Milk', 'list': 'X'})),
        isEmpty,
      );
    });

    testWidgets('the confirm sheet', (tester) async {
      await f.add(gmail, allGoogle);
      final p = await f.tasks.preview(
        reminder({
          'title': 'Milk',
          'due': '2026-12-12T17:00:00Z',
          'notes': '2 litres',
        }),
      );
      expect(
        p.headline,
        'Add "Milk" to the default list in the tasks of me@gmail.example',
      );
      expect(p.warnings.single, contains('keeps the date only'));
      await tester.pumpWidget(host(p.body));
      expect(find.textContaining('Due: '), findsOneWidget);
      expect(find.text('2 litres'), findsOneWidget);
      await checkAccessibility(tester);
      await f.add(outlook, allMicrosoft);
      final o = await f.tasks.preview(
        reminder({
          'title': 'Call',
          'list': 'Work',
          'due': '2026-12-12T17:00:00Z',
          'account_id': outlook.id,
        }),
      );
      expect(o.headline, contains('to "Work" in the tasks of me@work.example'));
      expect(o.warnings, isEmpty);
      final none = await f.tasks.preview(
        reminder({'title': 'x', 'account_id': 'nobody@x.example'}),
      );
      expect(none.headline, contains('(no account)'));
      expect(none.warnings, isEmpty);
      await tester.pumpWidget(host(none.body));
      expect(find.textContaining('Due'), findsNothing);
    });

    test('runs: the list, a retry, undo', () async {
      await expectLater(
        f.tasks.execute(reminder({'title': 'Milk'})),
        throwsA(isA<ServiceRefused>()),
      );
      await f.add(gmail, allGoogle);
      googleLists();
      f.api
        ..on('POST tasks.googleapis.com/tasks/v1/lists/L2/tasks', {'id': 't9'})
        ..on('DELETE tasks.googleapis.com/tasks/v1/lists/L2/tasks/t9', '', 204);
      final r = await f.tasks.execute(
        reminder({'title': 'Milk', 'list': 'Shop'}),
      );
      expect(r.result, {
        'provider': 'gmail',
        'list_id': 'L2',
        'task_id': 't9',
        'account_id': gmail.id,
      });
      await f.tasks.undo(reminder({}), r.result);
      await expectLater(
        f.tasks.undo(reminder({}), {'account_id': 'gone@x.example'}),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        f.tasks.execute(reminder({'title': 'Milk', 'list': 'Work'})),
        throwsA(
          isA<ServiceRefused>().having((e) => '$e', 'm', contains('"Work"')),
        ),
      );
      // A retry: found, or made after all.
      f.api
        ..on('GET $gTasks', {
          'items': [
            {'id': 't1', 'title': 'Milk'},
          ],
        })
        ..on('POST $gTasks', {'id': 't2'});
      final again = await f.tasks.execute(
        reminder({'title': 'Milk'}),
        retry: true,
      );
      expect(again.result['task_id'], 't1');
      expect(again.result['already_done'], isTrue);
      final fresh = await f.tasks.execute(
        reminder({'title': 'Eggs'}),
        retry: true,
      );
      expect(fresh.result['task_id'], 't2');
      f.api.on('GET $gLists', {'items': []});
      await expectLater(
        f.tasks.execute(reminder({'title': 'Milk'})),
        throwsA(
          isA<ServiceRefused>().having((e) => '$e', 'm', 'There are no lists.'),
        ),
      );
    });

    testWidgets('the editor', (tester) async {
      await f.add(gmail, allGoogle);
      await f.add(outlook, allMicrosoft);
      googleLists();
      f.api.on('GET $msLists', {
        'value': [
          {
            'id': 'D1',
            'displayName': 'Tasks',
            'wellknownListName': 'defaultList',
          },
        ],
      });
      Map<String, Object?>? saved;
      await tester.pumpWidget(
        host(
          TasksEditor(
            action: reminder({'title': '', 'list': 'Nope'}, missing: ['title']),
            connector: f.tasks,
            onChanged: (p) => saved = p,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await checkAccessibility(tester);
      expect(find.text('Still needed'), findsOneWidget);
      expect(find.text('There\'s no list called "Nope"'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Milk');
      await tester.enterText(find.widgetWithText(TextField, 'Notes'), 'Two');
      expect(saved, containsPair('notes', 'Two'));
      // Another list, then the default (left unnamed).
      await tester.tap(find.text('My Tasks'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Shop').last);
      await tester.pumpAndSettle();
      expect(saved, containsPair('list', 'Shop'));
      await tester.tap(find.text('Shop'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('My Tasks').last);
      await tester.pumpAndSettle();
      expect(saved!.containsKey('list'), isFalse);
      // Due, then not.
      await tester.tap(find.byIcon(Icons.event));
      await tester.pumpAndSettle();
      await pickOk(tester);
      expect(parseWhen(saved!['due']), isNotNull);
      await tester.tap(find.byTooltip('Clear Due'));
      await tester.pumpAndSettle();
      expect(saved!.containsKey('due'), isFalse);
      // Another account: its lists.
      await tester.tap(find.text('Home: me@gmail.example'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(outlook.address).last);
      await tester.pumpAndSettle();
      expect(saved, containsPair('account_id', outlook.id));
      expect(find.text('Tasks'), findsOneWidget);
    });

    testWidgets('the editor: no lists to choose from', (tester) async {
      await f.add(gmail, allGoogle);
      f.api.on('GET $gLists', {}, 500);
      await tester.pumpWidget(
        host(
          TasksEditor(
            action: reminder({'title': 'x'}, missing: ['due']),
            connector: f.tasks,
            onChanged: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('List'), findsNothing);
      expect(find.text('Still needed'), findsOneWidget);
    });
  });

  group('settings', () {
    testWidgets('an account missing calendar and tasks offers Reconnect', (
      tester,
    ) async {
      final f = Fixture();
      await f.add(gmail);
      await f.add(outlook, allMicrosoft);
      Uri? opened;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => f.core),
            credentialStoreProvider.overrideWithValue(f.creds),
            httpClientProvider.overrideWithValue(f.api.client),
            oauthProvidersProvider.overrideWithValue((
              google: googleP,
              microsoft: microsoftP,
            )),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: EmailAccountsSection(
                openBrowser: (url) async {
                  opened = url;
                  throw const OAuthFailed('closed the browser');
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Reconnect to allow its calendar and tasks'),
        findsOneWidget,
      );
      expect(find.byTooltip('Reconnect ${outlook.address}'), findsNothing);
      await tester.tap(find.byTooltip('Reconnect ${gmail.address}'));
      await realIo(tester);
      expect(opened?.host, 'auth.example');
      expect(find.text('closed the browser'), findsOneWidget);
      // Signed in again, with everything: the prompt goes.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => f.core),
            credentialStoreProvider.overrideWithValue(f.creds),
            httpClientProvider.overrideWithValue(f.api.client),
            oauthProvidersProvider.overrideWithValue((
              google: googleP,
              microsoft: microsoftP,
            )),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: EmailAccountsSection(
                key: const ValueKey(2),
                openBrowser: (url) async {
                  final q = url.queryParameters;
                  await hit(
                    Uri.parse(q['redirect_uri']!).replace(
                      queryParameters: {'code': 'c', 'state': q['state']},
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      f.api.on('POST auth.example/token', {
        'access_token': 'new',
        'scope': allGoogle.join(' '),
        'id_token': idToken({'email': gmail.address}),
      });
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Reconnect ${gmail.address}'));
      await realIo(tester);
      expect(find.text('Reconnected ${gmail.address}'), findsOneWidget);
      expect(find.textContaining('Reconnect to allow'), findsNothing);
    });
  });
}
