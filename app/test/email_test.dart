// The email connector (stage 4 PR 4), with no network: OAuth against a
// mock token endpoint and a real loopback redirect, the APIs mocked, SMTP
// and IMAP behind a fake transport.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:micnote/actions/action.dart';
import 'package:micnote/actions/connector.dart';
import 'package:micnote/connectors/credentials.dart';
import 'package:micnote/connectors/email/accounts.dart';
import 'package:micnote/connectors/email/attachments.dart';
import 'package:micnote/connectors/email/contacts.dart';
import 'package:micnote/connectors/email/email_connector.dart';
import 'package:micnote/connectors/email/markdown_preview.dart';
import 'package:micnote/connectors/email/mime.dart';
import 'package:micnote/connectors/email/senders.dart';
import 'package:micnote/connectors/oauth.dart';
import 'package:micnote/connectors/providers.dart';
import 'package:micnote/features/settings/email_accounts_section.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

import 'a11y.dart';

/// Settings in memory; nothing else.
class SettingsCore implements CoreClient {
  final settings = <String, Object?>{};

  @override
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async => switch (method) {
    'settings.get@1' => {
      'key': params['key'],
      'value': settings[params['key']],
    },
    'settings.set@1' => {
      'key': params['key'],
      'value': settings[params['key'] as String] = jsonDecode(
        jsonEncode(params['value']),
      ),
    },
    _ => throw CoreException(CoreStatus.invalid, 'unknown_method', method),
  };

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

String idToken(Map<String, Object?> claims) =>
    'h.${base64Url.encode(utf8.encode(jsonEncode(claims))).replaceAll('=', '')}.s';

final googleWithRevoke = OAuthProvider(
  name: 'Google',
  authorizeUrl: Uri.parse('https://auth.example/authorize'),
  tokenUrl: Uri.parse('https://auth.example/token'),
  revokeUrl: Uri.parse('https://auth.example/revoke'),
  clientId: 'cid',
  scopes: const ['openid', 'email'],
);

final google = OAuthProvider(
  name: 'Google',
  authorizeUrl: Uri.parse('https://auth.example/authorize'),
  tokenUrl: Uri.parse('https://auth.example/token'),
  clientId: 'cid',
  clientSecret: 'csecret',
  scopes: const ['openid', 'email'],
);

/// flutter_test answers every HttpClient request with 400; the loopback
/// redirect needs a real one.
class _RealHttp extends HttpOverrides {}

/// GETs `url` for real and returns the status.
Future<int> hit(Uri url) => HttpOverrides.runWithHttpOverrides(() async {
  final c = HttpClient();
  try {
    final r = await (await c.getUrl(url)).close();
    await r.drain<void>();
    return r.statusCode;
  } finally {
    c.close();
  }
}, _RealHttp());

void main() {
  group('OAuth', () {
    test('the PKCE challenge is RFC 7636\'s (appendix B)', () {
      expect(
        OAuthClient.challengeFor('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'),
        'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM',
      );
    });

    test('signs in through a loopback redirect', () async {
      Map<String, String>? form;
      final client = OAuthClient(
        MockClient((r) async {
          form = r.bodyFields;
          return http.Response(
            jsonEncode({
              'access_token': 'at',
              'refresh_token': 'rt',
              'expires_in': 3600,
              'id_token': idToken({'email': 'me@example.com', 'name': 'Me'}),
            }),
            200,
          );
        }),
        now: () => DateTime.utc(2026, 11, 29),
      );
      late Uri asked;
      final tokens = await client.signIn(google, (url) async {
        asked = url;
        final q = url.queryParameters;
        final back = Uri.parse(q['redirect_uri']!);
        // Someone else's request (no state): refused, and still waiting.
        expect(await hit(back), 400);
        expect(
          await hit(
            back.replace(
              queryParameters: {'code': 'c0de', 'state': q['state']},
            ),
          ),
          200,
        );
      });
      final q = asked.queryParameters;
      expect(asked.host, 'auth.example');
      expect(q['client_id'], 'cid');
      expect(q['code_challenge_method'], 'S256');
      expect(q['redirect_uri'], startsWith('http://127.0.0.1:'));
      expect(form!['code'], 'c0de');
      expect(form!['client_secret'], 'csecret');
      expect(
        OAuthClient.challengeFor(form!['code_verifier']!),
        q['code_challenge'],
        reason: 'the verifier matches the challenge sent',
      );
      expect(tokens.access, 'at');
      expect(tokens.refresh, 'rt');
      expect(tokens.email, 'me@example.com');
      expect(tokens.expiresAt, DateTime.utc(2026, 11, 29, 1));
    });

    test('a refused sign-in, and one that never comes back', () async {
      final client = OAuthClient(
        MockClient((r) async => http.Response('{}', 200)),
        timeout: const Duration(milliseconds: 200),
      );
      await expectLater(
        client.signIn(google, (url) async {
          final q = url.queryParameters;
          await hit(
            Uri.parse(q['redirect_uri']!).replace(
              queryParameters: {'error': 'access_denied', 'state': q['state']},
            ),
          );
        }),
        throwsA(
          isA<OAuthFailed>().having(
            (e) => '$e',
            'm',
            contains('access_denied'),
          ),
        ),
      );
      await expectLater(
        client.signIn(google, (_) async {}),
        throwsA(
          isA<OAuthFailed>().having((e) => '$e', 'm', contains('too long')),
        ),
      );
    });

    test('refreshing: rotated or kept, revoked, broken', () async {
      var reply = http.Response(
        jsonEncode({'access_token': 'a2', 'expires_in': 60}),
        200,
      );
      final client = OAuthClient(MockClient((r) async => reply));
      final old = OAuthTokens(
        access: 'a1',
        refresh: 'r1',
        expiresAt: DateTime(2000),
      );
      var t = await client.refresh(google, old);
      expect((t.access, t.refresh), ('a2', 'r1'), reason: 'kept');
      reply = http.Response(
        jsonEncode({'access_token': 'a3', 'refresh_token': 'r2'}),
        200,
      );
      t = await client.refresh(google, old);
      expect(t.refresh, 'r2', reason: 'rotated');
      reply = http.Response(jsonEncode({'error': 'invalid_grant'}), 400);
      await expectLater(
        client.refresh(google, old),
        throwsA(isA<ReconnectNeeded>()),
      );
      await expectLater(
        client.refresh(
          google,
          OAuthTokens(access: 'a', expiresAt: DateTime(2000)),
        ),
        throwsA(isA<ReconnectNeeded>()),
      );
      reply = http.Response('not json', 500);
      await expectLater(
        client.refresh(google, old),
        throwsA(isA<OAuthFailed>()),
      );
      reply = http.Response('{}', 200);
      await expectLater(
        client.refresh(google, old),
        throwsA(
          isA<OAuthFailed>().having(
            (e) => '$e',
            'm',
            contains('no access token'),
          ),
        ),
      );
      final offline = OAuthClient(
        MockClient((r) async => throw http.ClientException('down')),
      );
      await expectLater(
        offline.refresh(google, old),
        throwsA(isA<OAuthFailed>()),
      );
      // An ID token that isn't three parts, isn't base64 JSON, or isn't an
      // object: no claims, and no address taken from it.
      for (final odd in [
        'a.b',
        'a.!!!.c',
        'a.${base64Url.encode(utf8.encode('[1]'))}.c',
      ]) {
        reply = http.Response(
          jsonEncode({'access_token': 'a4', 'id_token': odd}),
          200,
        );
        expect((await client.refresh(google, old)).idClaims, isEmpty);
      }
      // Tokens round-trip; an odd ID token gives no claims.
      expect(OAuthTokens.fromJson(old.toJson()).refresh, 'r1');
      expect(old.staleAt(DateTime(1999)), isFalse);
      expect(old.staleAt(DateTime(2001)), isTrue);
    });

    test('revoking: best effort', () async {
      final t = OAuthTokens(access: 'a', expiresAt: DateTime(2000));
      Future<bool> revoke(OAuthProvider p, MockClientHandler h) =>
          OAuthClient(MockClient(h)).revoke(p, t);
      expect(
        await revoke(google, (r) async => http.Response('', 200)),
        isFalse,
      );
      expect(
        await revoke(googleWithRevoke, (r) async => http.Response('', 200)),
        isTrue,
      );
      expect(
        await revoke(
          googleWithRevoke,
          (r) async => throw http.ClientException('x'),
        ),
        isFalse,
      );
    });

    test('providers need this build\'s client IDs', () {
      expect(OAuthProvider.google(), isNull);
      expect(OAuthProvider.microsoft(), isNull);
      expect(
        OAuthProvider.google(id: 'x', secret: 's')!.scopes,
        contains('https://www.googleapis.com/auth/gmail.send'),
      );
      expect(OAuthProvider.microsoft(id: 'y')!.scopes, contains('Mail.Send'));
      expect(
        OAuthProvider.google(id: 'x')!.clientSecret,
        isNull,
        reason: 'no secret given to this build',
      );
    });
  });

  group('accounts', () {
    late SettingsCore core;
    late MemoryCredentialStore creds;
    var now = DateTime(2026, 11, 29);
    var refreshes = 0;
    final revoked = <String>[];

    EmailAccounts make({bool configured = true}) => EmailAccounts(
      core: core,
      credentials: creds,
      oauth: OAuthClient(
        MockClient((r) async {
          if (r.url.path == '/revoke') {
            revoked.add(r.bodyFields['token']!);
            return http.Response('', 200);
          }
          refreshes++;
          return http.Response(
            jsonEncode({
              'access_token': 'fresh$refreshes',
              'refresh_token': 'rot$refreshes',
              'expires_in': 3600,
              'id_token': idToken({'preferred_username': 'me@corp.example'}),
            }),
            200,
          );
        }),
        now: () => now,
      ),
      google: configured ? google : null,
      microsoft: configured ? googleWithRevoke : null,
      now: () => now,
    );

    setUp(() {
      core = SettingsCore();
      creds = MemoryCredentialStore();
      refreshes = 0;
    });

    test('added, found, updated, removed', () async {
      final accounts = make();
      expect(await accounts.list(), isEmpty);
      expect(await accounts.find(null), isNull);
      const imap = EmailAccount(
        provider: EmailProvider.imap,
        address: 'Me@Fast.example',
        smtp: MailServer(
          host: 'smtp.fast.example',
          port: 587,
          security: MailSecurity.starttls,
        ),
        imap: MailServer(host: 'imap.fast.example', port: 993),
        username: 'me',
      );
      await accounts.add(imap, 'app-pw');
      expect(creds.values[credentialKey('email', 'me@fast.example')], 'app-pw');
      expect(
        (await accounts.find('ME@fast.example'))!.smtp!.security,
        MailSecurity.starttls,
      );
      expect(await accounts.find('nobody@x'), isNull);
      expect(await accounts.password(imap), 'app-pw');
      await accounts.update(imap.copyWith(label: 'home', signature: 'M.'));
      final back = (await accounts.list()).single;
      expect((back.label, back.signature, back.username), ('home', 'M.', 'me'));
      await accounts.remove(imap.id);
      expect(await accounts.list(), isEmpty);
      expect(creds.values, isEmpty);
      await expectLater(
        accounts.password(imap),
        throwsA(isA<ReconnectNeeded>()),
      );
      core.settings[EmailAccounts.setting] = 'garbage';
      expect(await accounts.list(), isEmpty);
    });

    test('connected with OAuth; tokens renewed when stale', () async {
      final accounts = make();
      final a = await accounts.connect(EmailProvider.outlook, (url) async {
        final q = url.queryParameters;
        await hit(
          Uri.parse(q['redirect_uri']!)
              .replace(queryParameters: {'code': 'x', 'state': q['state']}),
        );
      });
      expect(a.address, 'me@corp.example');
      expect(a.label, 'Outlook');
      expect(await accounts.accessToken(a), 'fresh1', reason: 'still fresh');
      now = now.add(const Duration(hours: 2));
      expect(await accounts.accessToken(a), 'fresh2');
      expect(
        jsonDecode(creds.values[credentialKey('email', a.id)]!)['refresh'],
        'rot2',
        reason: 'the rotation is saved',
      );
      expect(await accounts.accessToken(a, force: true), 'fresh3');
      // Removed: revoked at the provider (best effort), deleted here.
      await accounts.remove(a.id);
      expect(revoked, ['rot3']);
      expect(creds.values, isEmpty);
      await expectLater(
        accounts.accessToken(a),
        throwsA(isA<ReconnectNeeded>()),
      );
    });

    test('removing one keeps the others; odd saved tokens', () async {
      final accounts = make();
      const a = EmailAccount(provider: EmailProvider.gmail, address: 'a@x.c');
      const b = EmailAccount(provider: EmailProvider.imap, address: 'b@x.c');
      await accounts.add(a, 'not tokens');
      await accounts.add(b, 'pw');
      await accounts.update(b.copyWith(name: 'Bee'));
      expect((await accounts.find(b.id))!.name, 'Bee');
      expect((await accounts.find(b.id))!.label, '', reason: 'kept');
      final before = revoked.length;
      await accounts.remove(a.id); // nothing to revoke: not JSON tokens
      expect(revoked.length, before);
      expect([for (final x in await accounts.list()) x.id], [b.id]);
    });

    test('a sign-in that doesn\'t say which address it is', () async {
      final accounts = EmailAccounts(
        core: core,
        credentials: creds,
        oauth: OAuthClient(
          MockClient(
            (r) async => http.Response(
              jsonEncode({
                'access_token': 't',
                'id_token': idToken({'name': 'No Address'}),
              }),
              200,
            ),
          ),
        ),
        google: google,
      );
      await expectLater(
        accounts.connect(EmailProvider.gmail, (url) async {
          final q = url.queryParameters;
          await hit(
            Uri.parse(q['redirect_uri']!)
                .replace(queryParameters: {'code': 'x', 'state': q['state']}),
          );
        }),
        throwsA(
          isA<OAuthFailed>().having(
            (e) => '$e',
            'm',
            contains("didn't say which address"),
          ),
        ),
      );
      expect(await accounts.list(), isEmpty);
    });

    test('without a client ID it can\'t connect', () async {
      final accounts = make(configured: false);
      await expectLater(
        accounts.connect(EmailProvider.gmail, (_) async {}),
        throwsA(isA<OAuthFailed>()),
      );
      await expectLater(
        accounts.accessToken(
          const EmailAccount(provider: EmailProvider.gmail, address: 'a@b.c'),
        ),
        throwsA(isA<ReconnectNeeded>()),
      );
      expect(accounts.providerFor(EmailProvider.imap), isNull);
    });
  });

  group('the message', () {
    test('its HTML is safe, whoever wrote the markdown', () {
      final html = safeHtml(
        'Hi **Jeff**,\n\n<script>alert(1)</script>\n\n'
        '<img src=x onerror=alert(1)> ![pic](https://t.example/p.png) '
        '[bad](javascript:alert(1)) [good](https://example.com) a & b',
      );
      expect(html, contains('<strong>Jeff</strong>'));
      expect(html, isNot(contains('<script')));
      expect(html, isNot(contains('<img')));
      expect(html, isNot(contains('javascript:')));
      expect(html, contains('bad'), reason: 'the text of a dropped link stays');
      expect(html, contains('<a href="https://example.com">good</a>'));
      expect(html, contains('&lt;script&gt;'));
      expect(html, contains('a &amp; b'));
      // Code keeps one level of escaping, as HTML needs.
      expect(
        safeHtml('`a < b && c`'),
        contains('<code>a &lt; b &amp;&amp; c</code>'),
      );
      expect(safeHtml('```\nif (a < b) {}\n```'), contains('if (a &lt; b) {}'));
    });

    const content = EmailContent(
      from: MailAddress('Me', 'me@example.com'),
      to: ['jeff@example.com'],
      cc: ['ann@example.com'],
      bcc: ['boss@example.com'],
      subject: 'Budget',
      bodyMarkdown: 'The **numbers**.',
      signature: 'Me\nMicnote',
    );

    test('headers, parts, and Bcc only where it belongs', () {
      final id = messageIdFor('0193abc');
      expect(id, '<0193abc@micnote.local>');
      final withBcc = buildMessage(
        content,
        messageId: id,
        withBcc: true,
      ).renderMessage();
      final without = buildMessage(
        content,
        messageId: id,
        withBcc: false,
      ).renderMessage();
      expect(withBcc, contains('Bcc: boss@example.com'));
      expect(without, isNot(contains('boss@example.com')));
      expect(without, contains('Message-Id: <0193abc@micnote.local>'));
      expect(without, contains('multipart/alternative'));
      expect(without, contains('Cc: ann@example.com'));
      expect(without, contains('Subject: Budget'));
      expect(content.fullMarkdown, endsWith('\n\n-- \nMe\nMicnote'));
      expect(content.recipients.map((r) => r.email), [
        'jeff@example.com',
        'ann@example.com',
        'boss@example.com',
      ]);
      const unsigned = EmailContent(
        from: MailAddress(null, 'me@example.com'),
        to: ['a@b.c'],
        subject: 's',
        bodyMarkdown: 'b',
      );
      expect(unsigned.fullMarkdown, 'b');
      expect(
        buildMessage(unsigned, messageId: id, withBcc: true).renderMessage(),
        isNot(contains('Cc:')),
      );
    });
  });

  group('senders', () {
    late SettingsCore core;
    late EmailAccounts accounts;
    const gmail = EmailAccount(
      provider: EmailProvider.gmail,
      address: 'me@gmail.com',
    );
    const content = EmailContent(
      from: MailAddress(null, 'me@gmail.com'),
      to: ['jeff@example.com'],
      bcc: ['boss@example.com'],
      subject: 'Hi',
      bodyMarkdown: 'Hello',
    );

    setUp(() async {
      core = SettingsCore();
      final creds = MemoryCredentialStore();
      accounts = EmailAccounts(
        core: core,
        credentials: creds,
        oauth: OAuthClient(
          MockClient(
            (r) async => http.Response(
              jsonEncode({'access_token': 'renewed', 'expires_in': 3600}),
              200,
            ),
          ),
        ),
        google: google,
        microsoft: google,
      );
      await accounts.add(
        gmail,
        jsonEncode(
          OAuthTokens(
            access: 'old',
            refresh: 'r',
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
          ).toJson(),
        ),
      );
    });

    test('Gmail: the raw message, renewed once on a 401', () async {
      final tokens = <String?>[];
      String? raw;
      var status = 401;
      final sender = GmailSender(
        MockClient((r) async {
          tokens.add(r.headers['authorization']);
          raw = jsonDecode(r.body)['raw'] as String;
          if (status == 401) {
            status = 200;
            return http.Response('', 401);
          }
          return http.Response(jsonEncode({'id': 'g1', 'threadId': 't1'}), 200);
        }),
        accounts,
      );
      final got = await sender.send(gmail, content, '<k@micnote.local>');
      expect(tokens, ['Bearer old', 'Bearer renewed']);
      expect(got, {
        'provider': 'gmail',
        'message_id': '<k@micnote.local>',
        'gmail_id': 'g1',
        'thread_id': 't1',
      });
      final text = utf8.decode(base64Url.decode(base64Url.normalize(raw!)));
      expect(
        text,
        contains('Bcc: boss@example.com'),
        reason: 'Gmail strips it',
      );
      expect(await sender.alreadySent(gmail, 'x'), isNull);
    });

    test('failures: busy is retryable, refused is not', () async {
      Future<Object> failure(http.Response r) async {
        try {
          await GmailSender(
            MockClient((_) async => r),
            accounts,
          ).send(gmail, content, 'i');
        } on Object catch (e) {
          return e;
        }
        fail('it sent');
      }

      expect(await failure(http.Response('', 503)), isA<RetryableError>());
      expect(await failure(http.Response('', 429)), isA<RetryableError>());
      final refused = await failure(
        http.Response(
          jsonEncode({
            'error': {'message': 'Invalid To header'},
          }),
          400,
        ),
      );
      expect(refused, isA<ServiceRefused>());
      expect('$refused', contains('Invalid To header'));
      expect(
        '${await failure(http.Response('oops', 403))}',
        contains('HTTP 403'),
      );
      final offline = GmailSender(
        MockClient((_) async => throw http.ClientException('down')),
        accounts,
      );
      await expectLater(
        offline.send(gmail, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
      final socket = GmailSender(
        MockClient((_) async => throw const SocketException('no route')),
        accounts,
      );
      await expectLater(
        socket.send(gmail, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
      final slow = GmailSender(
        MockClient((_) async => throw TimeoutException('slow')),
        accounts,
      );
      await expectLater(
        slow.send(gmail, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
      // Signed out: retryable, once reconnected.
      await accounts.remove(gmail.id);
      await expectLater(
        GmailSender(
          MockClient((_) async => http.Response('', 200)),
          accounts,
        ).send(gmail, content, 'i'),
        throwsA(
          isA<RetryableError>().having((e) => '$e', 'm', contains('Reconnect')),
        ),
      );
    });

    test('an error as text, or neither; a renewal that fails', () async {
      Future<String> why(String body) async {
        try {
          await GmailSender(
            MockClient((_) async => http.Response(body, 400)),
            accounts,
          ).send(gmail, content, 'i');
        } on ServiceRefused catch (e) {
          return '$e';
        }
        fail('it sent');
      }

      expect(
        await why(jsonEncode({'error': 'invalid_request'})),
        endsWith('invalid_request (HTTP 400)'),
      );
      expect(await why(jsonEncode({'error': 5})), endsWith('it: HTTP 400'));
      expect(await why(jsonEncode([1])), endsWith('it: HTTP 400'));

      // An expired token the provider won't renew (it's down): retryable.
      final stale = EmailAccounts(
        core: SettingsCore(),
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((_) async => http.Response('', 500))),
        google: google,
        microsoft: google,
      );
      await stale.add(
        gmail,
        jsonEncode(
          OAuthTokens(
            access: 'old',
            refresh: 'r',
            expiresAt: DateTime(2000),
          ).toJson(),
        ),
      );
      await expectLater(
        GmailSender(
          MockClient((_) async => http.Response('', 200)),
          stale,
        ).send(gmail, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
    });

    test('Graph: the JSON message, Bcc as its own list', () async {
      Map<String, Object?>? sent;
      final sender = GraphSender(
        MockClient((r) async {
          sent = jsonDecode(r.body) as Map<String, Object?>;
          return http.Response('', 202);
        }),
        accounts,
      );
      expect(await sender.send(gmail, content, '<k@m>'), {
        'provider': 'outlook',
        'message_id': '<k@m>',
      });
      final m = sent!['message']! as Map;
      expect((m['bccRecipients'] as List).single, {
        'emailAddress': {'address': 'boss@example.com'},
      });
      expect(m.containsKey('ccRecipients'), isFalse);
      await sender.send(
        gmail,
        const EmailContent(
          from: MailAddress(null, 'me@gmail.com'),
          to: ['jeff@example.com'],
          cc: ['ann@example.com'],
          subject: 'Hi',
          bodyMarkdown: 'Hello',
        ),
        '<k2@m>',
      );
      expect(((sent!['message']! as Map)['ccRecipients'] as List).single, {
        'emailAddress': {'address': 'ann@example.com'},
      });
      expect((m['internetMessageHeaders'] as List).single['value'], '<k@m>');
      expect(sent!['saveToSentItems'], isTrue);
      expect(await sender.alreadySent(gmail, 'x'), isNull);
      await expectLater(
        GraphSender(
          MockClient((_) async => http.Response('', 500)),
          accounts,
        ).send(gmail, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
    });

    test('SMTP: Bcc on the envelope only; the Sent copy keeps it', () async {
      const imap = EmailAccount(
        provider: EmailProvider.imap,
        address: 'me@fast.example',
      );
      await accounts.add(imap, 'pw');
      final t = FakeTransport();
      final sender = SmtpSender(t, accounts);
      final got = await sender.send(imap, content, '<k@m>');
      expect(got, {
        'provider': 'smtp',
        'message_id': '<k@m>',
        'sent_copy': true,
      });
      expect(t.password, 'pw');
      expect(t.envelope, contains('boss@example.com'));
      expect(t.sent!.renderMessage(), isNot(contains('boss@example.com')));
      expect(t.copied!.renderMessage(), contains('Bcc: boss@example.com'));
      // A Sent copy that fails doesn't make the send fail.
      t.appendFails = true;
      expect((await sender.send(imap, content, 'i'))['sent_copy'], isFalse);
      // Server replies: 4xx try later, 5xx no; no connection: later.
      for (final (reply, kind) in [
        ('451 try later', isA<RetryableError>()),
        ('550 no such user', isA<ServiceRefused>()),
      ]) {
        t.sendFails = SmtpException(SmtpClient('x'), SmtpResponse([reply]));
        await expectLater(sender.send(imap, content, 'i'), throwsA(kind));
      }
      t.sendFails = const SocketException('refused');
      await expectLater(
        sender.send(imap, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
      t.sendFails = TimeoutException('slow');
      await expectLater(
        sender.send(imap, content, 'i'),
        throwsA(isA<RetryableError>()),
      );
      // Already in Sent? Asked of IMAP; can't tell when it fails.
      t.inSentAnswer = true;
      expect(await sender.alreadySent(imap, '<k@m>'), isTrue);
      t.inSentFails = true;
      expect(await sender.alreadySent(imap, '<k@m>'), isNull);
    });
  });

  group('contacts', () {
    test('Google warms up once, then searches; Graph filters', () async {
      final core = SettingsCore();
      final accounts = EmailAccounts(
        core: core,
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((r) async => http.Response('{}', 500))),
        google: google,
        microsoft: google,
      );
      final token = jsonEncode(
        OAuthTokens(access: 't', expiresAt: DateTime(2100)).toJson(),
      );
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.gmail,
          address: 'g@x.example',
        ),
        token,
      );
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.outlook,
          address: 'o@x.example',
        ),
        token,
      );
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.imap,
          address: 'i@x.example',
        ),
        'pw',
      );
      final asked = <Uri>[];
      final search = ContactSearch(
        MockClient((r) async {
          asked.add(r.url);
          if (r.url.host == 'people.googleapis.com') {
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'person': {
                      'names': [
                        {'displayName': 'Jeff Park'},
                      ],
                      'emailAddresses': [
                        {'value': 'jeff@example.com'},
                      ],
                    },
                  },
                  {
                    'person': {'names': <Object?>[]},
                  },
                  {
                    'person': {
                      'emailAddresses': [
                        {'value': 'noname@example.com'},
                      ],
                    },
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'value': [
                {
                  'displayName': 'Jeff P',
                  'emailAddresses': [
                    {'address': 'JEFF@example.com'},
                  ],
                },
                {'displayName': 'Nobody', 'emailAddresses': <Object?>[]},
                {
                  'emailAddresses': [
                    {'address': 'maria@example.com'},
                  ],
                },
              ],
            }),
            200,
          );
        }),
        accounts,
      );
      final found = await search.search('Jeff');
      expect(found.map((c) => c.toJson()), [
        {
          'name': 'Jeff Park',
          'emails': ['jeff@example.com'],
        },
        {
          'name': 'noname@example.com',
          'emails': ['noname@example.com'],
        },
        {
          'name': 'maria@example.com',
          'emails': ['maria@example.com'],
        },
      ]);
      expect(asked[0].queryParameters['query'], '', reason: 'the warm-up');
      expect(asked[1].queryParameters['query'], 'Jeff');
      expect(
        asked[2].queryParameters[r'$filter'],
        "startswith(displayName,'Jeff')",
      );
      await search.search("o'brien@example.com");
      expect(
        asked.last.queryParameters[r'$filter'],
        "emailAddresses/any(e:e/address eq 'o''brien@example.com')",
      );
      expect(
        asked.where((u) => u.queryParameters['query'] == ''),
        hasLength(1),
      );
      expect(await search.search('  '), isEmpty);
      // An account that fails is skipped.
      final broken = ContactSearch(
        MockClient((r) async => http.Response('', 500)),
        accounts,
      );
      expect(await broken.search('Jeff'), isEmpty);
    });

    test('names worth looking up', () {
      expect(namesIn('Email Jeff and Maria Lopez about the budget.'), [
        'Jeff',
        'Maria Lopez',
      ]);
      expect(namesIn('Tell Ann. Then ask Bob, Carol and Dave.'), [
        'Ann',
        'Bob',
        'Carol',
      ]);
      expect(namesIn('remind me on Monday'), isEmpty);
      expect(namesIn("email O'Neil"), ["O'Neil"]);
    });
  });

  group('the connector', () {
    late SettingsCore core;
    late EmailAccounts accounts;
    late FakeSender sender;
    late EmailConnector email;
    late List<Contact> known;

    setUp(() async {
      core = SettingsCore();
      accounts = EmailAccounts(
        core: core,
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((r) async => http.Response('{}', 500))),
      );
      sender = FakeSender();
      known = [
        const Contact('Jeff', ['jeff@example.com']),
      ];
      email = EmailConnector(
        accounts: accounts,
        contacts: FakeContacts(() => known, accounts),
        senders: {EmailProvider.imap: sender},
      );
    });

    ActionView draft(Map<String, Object?> params, {String key = 'key1'}) =>
        ActionView({
          'id': 1,
          'item': 1,
          'recording': 1,
          'connector': 'email',
          'type': 'send_email',
          'state': 'confirming',
          'revision': 1,
          'idempotency_key': key,
          'draft': {'params': params},
        });

    final good = {
      'to': ['jeff@example.com'],
      'cc': ['ann@example.com'],
      'subject': 'Budget',
      'body_markdown': 'Numbers.',
    };

    test('checks: no account, then each field', () async {
      expect(
        (await email.validate(draft(good))).single.message,
        contains('Connect an email account'),
      );
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.imap,
          address: 'me@x.example',
          signature: 'Me',
        ),
        'pw',
      );
      expect(await email.validate(draft(good)), isEmpty);
      expect(
        (await email.validate(
          draft({...good, 'account_id': 'other@x.example'}),
        )).single.message,
        contains("isn't connected"),
      );
      final bad = await email.validate(
        draft({
          'to': <String>[],
          'bcc': ['not-an-address'],
          'subject': ' ',
          'body_markdown': '',
        }),
      );
      expect(bad.map((e) => e.field), [
        'to',
        'bcc',
        'subject',
        'body_markdown',
      ]);
      expect(isEmailAddress('a.b+c@d.example'), isTrue);
      expect(isEmailAddress('Jeff <jeff@example.com>'), isFalse);
    });

    test('the preview: exactly what goes, and what to look at twice', () async {
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.imap,
          address: 'me@x.example',
          signature: 'Me',
        ),
        'pw',
      );
      final p = await email.preview(
        draft({
          ...good,
          'bcc': ['boss@example.com'],
        }),
      );
      expect(p.headline, 'Send an email from me@x.example to jeff@example.com');
      expect(p.warnings, [
        'ann@example.com is not in your contacts.',
        'boss@example.com is not in your contacts.',
        "Bcc: boss@example.com get a copy the others don't see.",
      ]);
      final none = EmailConnector(
        accounts: EmailAccounts(
          core: SettingsCore(),
          credentials: MemoryCredentialStore(),
          oauth: OAuthClient(MockClient((r) async => http.Response('', 500))),
        ),
        contacts: FakeContacts(() => known, accounts),
        senders: const {},
      );
      expect(
        (await none.preview(draft(good))).headline,
        contains('(no account)'),
      );
    });

    testWidgets('the preview shows the exact message', (tester) async {
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('micnote_prev'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/plan.txt')..writeAsStringSync('the plan');
      final a = (await tester.runAsync(() => describeFile(f.path)))!;
      await tester.runAsync(
        () => accounts.add(
          const EmailAccount(
            provider: EmailProvider.imap,
            address: 'me@x.example',
            signature: 'Me',
          ),
          'pw',
        ),
      );
      Future<void> show(Map<String, Object?> params) async {
        final p = (await tester.runAsync(() => email.preview(draft(params))))!;
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: p.body)));
      }

      await show({
        ...good,
        'bcc': ['boss@example.com'],
        'attachments': [a.toJson()],
      });
      expect(find.text('To: jeff@example.com'), findsOneWidget);
      expect(find.text('Cc: ann@example.com'), findsOneWidget);
      expect(find.text('Bcc: boss@example.com'), findsOneWidget);
      expect(find.text('Subject: Budget'), findsOneWidget);
      expect(find.textContaining('Numbers.'), findsOneWidget);
      expect(find.text('plan.txt (8 B)'), findsOneWidget);
      expect(find.byType(Divider), findsNWidgets(2));
      await checkAccessibility(tester);
      // No Cc, no Bcc, no files: none shown.
      await show({...good, 'cc': <String>[]});
      expect(find.textContaining('Cc:'), findsNothing);
      expect(find.textContaining('Bcc:'), findsNothing);
      expect(find.byType(Divider), findsOneWidget);
    });

    test('sends from the account; a retry looks in Sent first', () async {
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.imap,
          address: 'me@x.example',
          name: 'Me',
          signature: 'Sig',
        ),
        'pw',
      );
      final r = await email.execute(draft(good, key: 'abc'));
      expect(r.result['message_id'], '<abc@micnote.local>');
      expect(sender.content!.from.personalName, 'Me');
      expect(sender.content!.fullMarkdown, endsWith('Sig'));
      expect(sender.asked, isEmpty, reason: 'a first run sends');
      sender.inSent = true;
      final again = await email.execute(draft(good, key: 'abc'), retry: true);
      expect(again.result['already_sent'], isTrue);
      expect(sender.sends, 1);
      sender.inSent = null; // can't tell: sends
      await email.execute(draft(good), retry: true);
      expect(sender.sends, 2);
      await expectLater(
        email.execute(draft({...good, 'account_id': 'gone@x.example'})),
        throwsA(isA<StateError>()),
      );
      final noSender = EmailConnector(
        accounts: accounts,
        contacts: FakeContacts(() => known, accounts),
        senders: const {},
      );
      await expectLater(
        noSender.execute(draft(good)),
        throwsA(isA<StateError>()),
      );
      expect(email.canUndo('send_email'), isFalse);
      await expectLater(
        email.undo(draft(good), const {}),
        throwsA(isA<StateError>()),
      );
      expect(email.sendWindow('send_email'), const Duration(seconds: 10));
      expect(email.sendWindow('other'), isNull);
      expect(email.definition, isNull);
      expect(email.id, 'email');
    });

    test('the planner\'s lookups', () async {
      await accounts.add(
        const EmailAccount(
          provider: EmailProvider.imap,
          address: 'Me@X.example',
          label: 'work',
        ),
        'pw',
      );
      expect(await email.fetchers['email.accounts']!({}), [
        {'id': 'me@x.example', 'address': 'Me@X.example', 'label': 'work'},
      ]);
      expect(
        await email.fetchers['contacts.lookup']!({
          'said': 'email Jeff',
          'text': 'Email Jeff',
        }),
        [
          {
            'name': 'Jeff',
            'emails': ['jeff@example.com'],
          },
        ],
      );
    });
  });

  testWidgets('the preview shows what the HTML part says', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownPreview(
              '# Plan\n\nHi **Jeff**, _see_ `x < y` & [the doc](https://e.example).\n\n'
              '- one\n- two\n  1. nested\n\n> quoted\n\n```\ncode\n```\n\n---\n\n'
              '<script>alert(1)</script> ![pic](https://t.example/p.png) ~~old~~',
            ),
          ),
        ),
      ),
    );
    final text = tester
        .widgetList<RichText>(find.byType(RichText, skipOffstage: false))
        .map((r) => r.text.toPlainText())
        .join('\n');
    expect(text, contains('Plan'));
    expect(text, contains('Hi Jeff, see x < y & the doc.'));
    expect(
      text,
      contains('<script>alert(1)</script>'),
      reason: 'shown as text',
    );
    expect(text, isNot(contains('pic')), reason: 'images are dropped');
    expect(text, contains('nested'));
    expect(text, contains('quoted'));
    expect(text, contains('code'));
    expect(text, contains('old'));
    expect(find.text('•', skipOffstage: false), findsNWidgets(2));
    expect(find.text('1.', skipOffstage: false), findsOneWidget);
    expect(find.byType(Divider, skipOffstage: false), findsOneWidget);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: MarkdownPreview('  '))),
    );
    expect(find.text('Nothing written yet.'), findsOneWidget);
  });

  testWidgets('the preview: every heading, tables, loose lists, breaks', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownPreview(
              '## Two\n\n### Three\n\n#### Four\n\n'
              '| a | b |\n|---|---|\n| 1 | 2 |\n\n'
              '- loose one\n\n- loose two\n\n'
              'line one  \nline two\n\n'
              '- [ ] a task\n\n'
              'See [the plan](javascript:alert(1)) and [x](<>)[^1].\n\n'
              '[^1]: a note',
            ),
          ),
        ),
      ),
    );
    final text = tester
        .widgetList<RichText>(find.byType(RichText, skipOffstage: false))
        .map((r) => r.text.toPlainText())
        .join('\n');
    for (final h in ['Two', 'Three', 'Four']) {
      expect(text, contains(h));
    }
    expect(text, contains('a | b\n1 | 2'), reason: 'a table, a row a line');
    expect(text, contains('loose one'));
    expect(text, contains('line one\nline two'), reason: 'a hard break');
    expect(text, contains('a task'));
    expect(text, contains('See the plan and x'), reason: 'unsafe: text only');
    expect(text, contains('a note'));
  });

  test(
    'the parser makes only elements at the top, text or elements inside',
    () {
      // What MarkdownPreview's coverage:ignore lines rely on.
      void walk(md.Node n, {required bool top}) {
        expect(top ? n is md.Element : n is md.Element || n is md.Text, isTrue);
        if (n is md.Element) {
          for (final k in n.children ?? const <md.Node>[]) {
            walk(k, top: false);
          }
        }
      }

      for (final n in safeNodes(
        'text\n\n<div>x</div>\n\n&amp;\n\n[a]: https://x\n\na  \nb\n\n'
        '- [x] done\n\n| a |\n|---|\n| 1 |\n\n[^1]\n\n[^1]: n\n\n'
        '<https://x.example> www.x.example\n\n***\n\n    code\n\nS\n===',
      )) {
        walk(n, top: true);
      }
    },
  );

  group('attachments', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('micnote_att'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('described when attached; refused if changed or gone', () async {
      final f = File('${dir.path}/q3.pdf')..writeAsStringSync('numbers');
      final a = await describeFile(f.path);
      expect((a.name, a.size), ('q3.pdf', 7));
      expect(a.sha256, hasLength(64));
      expect(Attachment.fromJson(a.toJson()).sha256, a.sha256);
      expect(await loadAttachment(a), utf8.encode('numbers'));
      f.writeAsStringSync('changed');
      await expectLater(
        loadAttachment(a),
        throwsA(
          isA<AttachmentChanged>().having(
            (e) => '$e',
            'm',
            contains('changed'),
          ),
        ),
      );
      f.deleteSync();
      await expectLater(
        loadAttachment(a),
        throwsA(
          isA<AttachmentChanged>().having(
            (e) => '$e',
            'm',
            contains('no longer'),
          ),
        ),
      );
      expect(
        attachmentsIn({
          'attachments': [a.toJson(), 'odd'],
        }).single.name,
        'q3.pdf',
      );
      expect(attachmentsIn(const {}), isEmpty);
      expect(sizeLabel(10), '10 B');
      expect(sizeLabel(2048), '2 KB');
      expect(sizeLabel(3 * 1024 * 1024), '3.0 MB');
      expect(
        attachmentLimit(EmailProvider.outlook),
        lessThan(attachmentLimit(EmailProvider.gmail)),
      );
    });

    test('in the message, and in Graph\'s JSON', () async {
      final file = FileToSend(
        'notes.txt',
        Uint8List.fromList(utf8.encode('hello')),
      );
      expect(file.mediaType.text, 'text/plain');
      final c = const EmailContent(
        from: MailAddress(null, 'me@x.example'),
        to: ['jeff@example.com'],
        subject: 'S',
        bodyMarkdown: 'B',
      ).withFiles([file]);
      final text = buildMessage(
        c,
        messageId: '<i@m>',
        withBcc: false,
      ).renderMessage();
      expect(text, contains('multipart/mixed'));
      expect(text, contains('multipart/alternative'));
      expect(text, contains('notes.txt'));
      expect(text, contains(base64.encode(utf8.encode('hello'))));
      Map<String, Object?>? sent;
      final accounts = EmailAccounts(
        core: SettingsCore(),
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((r) async => http.Response('', 500))),
        microsoft: google,
      );
      const outlook = EmailAccount(
        provider: EmailProvider.outlook,
        address: 'me@x.example',
      );
      await accounts.add(
        outlook,
        jsonEncode(
          OAuthTokens(access: 't', expiresAt: DateTime(2100)).toJson(),
        ),
      );
      await GraphSender(
        MockClient((r) async {
          sent = jsonDecode(r.body) as Map<String, Object?>;
          return http.Response('', 202);
        }),
        accounts,
      ).send(outlook, c, '<i@m>');
      final att =
          ((sent!['message']! as Map)['attachments'] as List).single as Map;
      expect(att['name'], 'notes.txt');
      expect(att['contentType'], 'text/plain');
      expect(att['contentBytes'], base64.encode(utf8.encode('hello')));
    });

    test(
      'the connector: limits, the preview, sending what was confirmed',
      () async {
        final accounts = EmailAccounts(
          core: SettingsCore(),
          credentials: MemoryCredentialStore(),
          oauth: OAuthClient(MockClient((r) async => http.Response('', 500))),
        );
        final sender = FakeSender();
        final email = EmailConnector(
          accounts: accounts,
          contacts: FakeContacts(
            () => [
              const Contact('Jeff', ['jeff@example.com']),
            ],
            accounts,
          ),
          senders: {EmailProvider.imap: sender, EmailProvider.outlook: sender},
        );
        final f = File('${dir.path}/plan.txt')..writeAsStringSync('the plan');
        final a = await describeFile(f.path);
        ActionView draft(List<Map<String, Object?>> files, {String? account}) =>
            ActionView({
              'id': 1,
              'connector': 'email',
              'type': 'send_email',
              'state': 'confirming',
              'revision': 1,
              'idempotency_key': 'k',
              'draft': {
                'params': {
                  'to': ['jeff@example.com'],
                  'subject': 'S',
                  'body_markdown': 'B',
                  'account_id': ?account,
                  'attachments': files,
                },
              },
            });
        await accounts.add(
          const EmailAccount(
            provider: EmailProvider.imap,
            address: 'me@x.example',
          ),
          'pw',
        );
        expect(await email.validate(draft([a.toJson()])), isEmpty);
        final huge = {...a.toJson(), 'size': 30 * 1024 * 1024};
        expect(
          (await email.validate(draft([huge]))).single.field,
          'attachments',
        );
        await accounts.add(
          const EmailAccount(
            provider: EmailProvider.outlook,
            address: 'o@x.example',
          ),
          jsonEncode(
            OAuthTokens(access: 't', expiresAt: DateTime(2100)).toJson(),
          ),
        );
        final four = {...a.toJson(), 'size': 4 * 1024 * 1024};
        expect(
          (await email.validate(draft([four], account: 'o@x.example')))
              .single
              .message,
          contains('outlook takes 3.0 MB'),
        );
        final p = await email.preview(draft([a.toJson()]));
        expect(p.warnings, contains('Attached: plan.txt (8 B).'));
        // Sent with the bytes; refused once the file changes.
        await email.execute(draft([a.toJson()]));
        expect(utf8.decode(sender.content!.files.single.bytes), 'the plan');
        f.writeAsStringSync('another plan');
        await expectLater(
          email.execute(draft([a.toJson()])),
          throwsA(
            isA<ServiceRefused>().having((e) => '$e', 'm', contains('changed')),
          ),
        );
        if (!Platform.isWindows &&
            Process.runSync('id', ['-u']).stdout.toString().trim() != '0') {
          final locked = File('${dir.path}/locked.txt')..writeAsStringSync('x');
          final l = await describeFile(locked.path);
          Process.runSync('chmod', ['000', locked.path]);
          await expectLater(
            email.execute(draft([l.toJson()])),
            throwsA(
              isA<ServiceRefused>().having(
                (e) => '$e',
                'm',
                contains("can't be read"),
              ),
            ),
          );
          Process.runSync('chmod', ['644', locked.path]);
        }
      },
    );
  });

  group('screens', () {
    testWidgets('the editor: account, chips, suggestions, what is missing', (
      tester,
    ) async {
      final core = SettingsCore();
      final accounts = EmailAccounts(
        core: core,
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((r) async => http.Response('', 500))),
      );
      await tester.runAsync(() async {
        await accounts.add(
          const EmailAccount(
            provider: EmailProvider.imap,
            address: 'me@x.example',
            label: 'Work',
          ),
          'pw',
        );
        await accounts.add(
          const EmailAccount(
            provider: EmailProvider.imap,
            address: 'two@x.example',
          ),
          'pw',
        );
      });
      final tmp = await tester.runAsync(
        () => Directory.systemTemp.createTemp('micnote_edit'),
      );
      addTearDown(() => tmp!.deleteSync(recursive: true));
      final q3 = File('${tmp!.path}/q3.txt')..writeAsStringSync('numbers');
      var picked = [q3.path, q3.path];
      final connector = EmailConnector(
        accounts: accounts,
        contacts: FakeContacts(
          () => [
            const Contact('Jeff Park', ['jeff@example.com']),
          ],
          accounts,
        ),
        senders: const {},
        pickFiles: () async => picked,
      );
      final changes = <Map<String, Object?>>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: connector.editor(
                ActionView({
                  'id': 1,
                  'connector': 'email',
                  'type': 'send_email',
                  'state': 'draft',
                  'revision': 1,
                  'draft': {
                    'params': {
                      'to': <String>[],
                      'subject': 'Budget',
                      'account_id': 'nobody',
                    },
                    'missing_fields': ['to', 'body_markdown'],
                  },
                }),
                changes.add,
              )!,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await checkAccessibility(tester);
      expect(find.text('Work: me@x.example'), findsOneWidget);
      expect(find.text('Still needed'), findsNWidgets(2));
      final to = find.widgetWithText(TextField, 'To');
      await tester.enterText(to, 'not an address');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.textContaining("isn't an email address"), findsOneWidget);
      await tester.enterText(to, 'Je');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Jeff Park'));
      await tester.pumpAndSettle();
      expect(changes.last['to'], ['jeff@example.com']);
      expect(
        find.widgetWithText(InputChip, 'jeff@example.com'),
        findsOneWidget,
      );
      // Nothing typed: nothing added. A second, then the first removed.
      await tester.enterText(to, '  ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(changes.last['to'], ['jeff@example.com']);
      await tester.enterText(to, 'ann2@example.com');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(changes.last['to'], ['jeff@example.com', 'ann2@example.com']);
      Finder deleteOn(String chip) => find.descendant(
        of: find.ancestor(
          of: find.textContaining(chip),
          matching: find.byType(InputChip),
        ),
        matching: find.byTooltip('Delete'),
      );
      await tester.tap(deleteOn('jeff@example.com'));
      await tester.pumpAndSettle();
      expect(changes.last['to'], ['ann2@example.com']);
      await tester.tap(deleteOn('ann2@example.com'));
      await tester.pumpAndSettle();
      expect(changes.last['to'], isEmpty);
      await tester.enterText(
        find.widgetWithText(TextField, 'Cc'),
        'ann@example.com',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(changes.last['cc'], ['ann@example.com']);
      await tester.enterText(
        find.widgetWithText(TextField, 'Message'),
        'Hi **there**',
      );
      await tester.tap(find.text('Preview'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Message'), findsNothing);
      expect(find.byType(MarkdownPreview), findsOneWidget);
      await tester.tap(find.text('Write'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Subject'), 'B2');
      expect(changes.last['subject'], 'B2');
      expect(changes.last['body_markdown'], 'Hi **there**');
      // Attaching: the picked files, each once; one that isn't there.
      await tester.ensureVisible(find.text('Attach files'));
      await tester.runAsync(() async {
        await tester.tap(find.text('Attach files'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('q3.txt'), findsOneWidget);
      expect((changes.last['attachments']! as List).length, 1);
      picked = ['/no/such/file.txt'];
      await tester.runAsync(() async {
        await tester.tap(find.text('Attach files'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't attach"), findsOneWidget);
      picked = [];
      await tester.tap(find.text('Attach files'));
      await tester.pumpAndSettle();
      // A second file; then the first removed, the second kept.
      final notes = File('${tmp.path}/notes.txt')..writeAsStringSync('n');
      picked = [notes.path];
      await tester.runAsync(() async {
        await tester.tap(find.text('Attach files'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();
      expect((changes.last['attachments']! as List).length, 2);
      await tester.tap(deleteOn('q3.txt'));
      await tester.pumpAndSettle();
      expect(
        [for (final a in changes.last['attachments']! as List) a['name']],
        ['notes.txt'],
      );
      await tester.tap(deleteOn('notes.txt'));
      await tester.pumpAndSettle();
      expect(changes.last['attachments'], isEmpty);
      await tester.ensureVisible(find.text('Work: me@x.example'));
      await tester.tap(find.text('Work: me@x.example'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('two@x.example').last);
      await tester.pumpAndSettle();
      expect(changes.last['account_id'], 'two@x.example');
    });

    testWidgets('the editor with no account says where to add one', (
      tester,
    ) async {
      final accounts = EmailAccounts(
        core: SettingsCore(),
        credentials: MemoryCredentialStore(),
        oauth: OAuthClient(MockClient((r) async => http.Response('', 500))),
      );
      final connector = EmailConnector(
        accounts: accounts,
        contacts: FakeContacts(() => const [], accounts),
        senders: const {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: connector.editor(
                ActionView({
                  'id': 1,
                  'connector': 'email',
                  'type': 'send_email',
                  'state': 'draft',
                  'revision': 1,
                  'draft': {'params': <String, Object?>{}},
                }),
                (_) {},
              )!,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('add one in Settings'), findsOneWidget);
    });

    testWidgets('settings: connecting needs a client ID; IMAP is added', (
      tester,
    ) async {
      final core = SettingsCore();
      final creds = MemoryCredentialStore();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            credentialStoreProvider.overrideWithValue(creds),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: EmailAccountsSection()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('No email account connected yet.'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(
              find.ancestor(
                of: find.text('Connect Gmail'),
                matching: find.byWidgetPredicate((w) => w is OutlinedButton),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(
        find.textContaining('no client ID for Gmail or Outlook'),
        findsOneWidget,
      );
      await tester.tap(find.text('Other (IMAP/SMTP)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(find.text('An email address'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Address'),
        'me@fast.example',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'App password'),
        'pw',
      );
      expect(find.text('smtp.fast.example'), findsOneWidget, reason: 'guessed');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Port').first,
        '587',
      );
      await tester.pump();
      expect(find.text('Port 587: STARTTLS'), findsOneWidget);
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(find.text('Mail'), findsOneWidget);
      expect(creds.values[credentialKey('email', 'me@fast.example')], 'pw');
      final saved =
          (core.settings[EmailAccounts.setting]! as List).single as Map;
      expect((saved['smtp'] as Map)['security'], 'starttls');
      // Named, then removed.
      await tester.tap(find.byTooltip('Edit me@fast.example'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Called'), 'home');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('home'), findsOneWidget);
      await tester.tap(find.byTooltip('Remove me@fast.example'));
      await tester.pumpAndSettle();
      expect(find.text('No email account connected yet.'), findsOneWidget);
      expect(creds.values, isEmpty);
    });

    testWidgets('settings: Outlook connected; dialogs cancelled', (
      tester,
    ) async {
      final core = SettingsCore();
      final token = MockClient(
        (r) async => http.Response(
          jsonEncode({
            'access_token': 't',
            'refresh_token': 'r',
            'id_token': idToken({'preferred_username': 'me@corp.example'}),
          }),
          200,
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
            httpClientProvider.overrideWithValue(token),
            oauthProvidersProvider.overrideWithValue((
              google: google,
              microsoft: googleWithRevoke,
            )),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: EmailAccountsSection(
                  openBrowser: (url) async {
                    final q = url.queryParameters;
                    await hit(
                      Uri.parse(q['redirect_uri']!).replace(
                        queryParameters: {'code': 'x', 'state': q['state']},
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('no client ID'), findsNothing);
      await tester.tap(find.text('Connect Outlook'));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.text('Connected me@corp.example'), findsOneWidget);
      expect(find.text('Outlook'), findsOneWidget, reason: 'listed');
      // Editing, cancelled: nothing changes.
      await tester.tap(find.byTooltip('Edit me@corp.example'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Called'), 'X');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Outlook'), findsOneWidget);
      // Adding, cancelled: nothing added. An address typed a letter at a
      // time has no domain to guess from until its @.
      await tester.tap(find.text('Other (IMAP/SMTP)'));
      await tester.pumpAndSettle();
      final address = find.widgetWithText(TextFormField, 'Address');
      await tester.enterText(address, 'me');
      await tester.pump();
      expect(find.text('smtp.'), findsNothing);
      await tester.enterText(address, 'me@b.example');
      await tester.pump();
      expect(find.text('smtp.b.example'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(
        (core.settings[EmailAccounts.setting]! as List).length,
        1,
        reason: 'only Outlook',
      );
    });

    testWidgets('settings: a list that fails says so', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            emailAccountListProvider.overrideWith(
              (ref) async => throw StateError('the store is locked'),
            ),
          ],
          child: const MaterialApp(
            home: Scaffold(body: EmailAccountsSection()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('the store is locked'), findsOneWidget);
    });

    testWidgets('settings: connecting Gmail when the build can', (
      tester,
    ) async {
      final core = SettingsCore();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
            oauthProvidersProvider.overrideWithValue((
              google: google,
              microsoft: null,
            )),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: EmailAccountsSection(
                openBrowser: (url) async => throw StateError('no browser here'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('no client ID for Outlook'), findsOneWidget);
      await tester.tap(find.text('Connect Gmail'));
      // Binding the loopback server is real I/O.
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('no browser here'), findsOneWidget);
    });
  });
}

class FakeTransport implements MailTransport {
  String? password;
  MimeMessage? sent;
  MimeMessage? copied;
  List<String> envelope = [];
  bool appendFails = false;
  Object? sendFails;
  bool inSentAnswer = false;
  bool inSentFails = false;

  @override
  Future<void> send(
    EmailAccount a,
    String password,
    MimeMessage message,
    List<MailAddress> envelope,
  ) async {
    if (sendFails case final e?) throw e;
    this.password = password;
    sent = message;
    this.envelope = [for (final m in envelope) m.email];
  }

  @override
  Future<void> appendToSent(
    EmailAccount a,
    String password,
    MimeMessage m,
  ) async {
    if (appendFails) throw StateError('no Sent folder');
    copied = m;
  }

  @override
  Future<bool> inSent(EmailAccount a, String password, String messageId) async {
    if (inSentFails) throw const SocketException('down');
    return inSentAnswer;
  }
}

class FakeSender implements MailSender {
  EmailContent? content;
  int sends = 0;
  bool? inSent;
  final asked = <String>[];

  @override
  Future<Map<String, Object?>> send(
    EmailAccount account,
    EmailContent content,
    String messageId,
  ) async {
    sends++;
    this.content = content;
    return {'provider': 'smtp', 'message_id': messageId};
  }

  @override
  Future<bool?> alreadySent(EmailAccount account, String messageId) async {
    asked.add(messageId);
    return inSent;
  }
}

class FakeContacts extends ContactSearch {
  FakeContacts(this.known, EmailAccounts accounts)
    : super(MockClient((_) async => http.Response('', 500)), accounts);

  final List<Contact> Function() known;

  @override
  Future<List<Contact>> search(String query, {int limit = 10}) async => [
    for (final c in known())
      if (c.name.toLowerCase().contains(query.toLowerCase()) ||
          c.emails.any((e) => e.toLowerCase() == query.toLowerCase()))
        c,
  ];
}
