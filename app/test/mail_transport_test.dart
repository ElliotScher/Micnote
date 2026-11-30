// The real SMTP and IMAP code (EnoughMailTransport) against a scripted mail
// server on 127.0.0.1: TLS with a test-only certificate (test/fixtures,
// trusted for these tests alone), or a plain connection whose STARTTLS the
// server refuses. What it checks is what the app sends and how it reads the
// answers; a real server's quirks are the "one real send" still to do.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:enough_mail/enough_mail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/connectors/email/accounts.dart';
import 'package:micnote/connectors/email/senders.dart';

/// One connection's bytes, read a line or a count at a time.
class Conn {
  Conn(this.socket) {
    socket.listen(
      (data) {
        _buf.addAll(data);
        _wake();
      },
      onDone: () {
        _closed = true;
        _wake();
      },
      onError: (Object _) {
        _closed = true;
        _wake();
      },
    );
  }

  final Socket socket;
  final _buf = <int>[];
  bool _closed = false;
  Completer<void>? _more;

  void _wake() {
    final m = _more;
    _more = null;
    m?.complete();
  }

  Future<void> _wait() {
    final m = _more = Completer<void>();
    return m.future;
  }

  /// The next line without its CRLF; null once the client has gone.
  Future<String?> line() async {
    while (true) {
      for (var i = 0; i + 1 < _buf.length; i++) {
        if (_buf[i] == 13 && _buf[i + 1] == 10) {
          final l = utf8.decode(_buf.sublist(0, i));
          _buf.removeRange(0, i + 2);
          return l;
        }
      }
      if (_closed) return null;
      await _wait();
    }
  }

  Future<List<int>> take(int n) async {
    while (_buf.length < n) {
      if (_closed) throw StateError('closed before $n bytes');
      await _wait();
    }
    final got = _buf.sublist(0, n);
    _buf.removeRange(0, n);
    return got;
  }

  void send(String s) => socket.write('$s\r\n');
}

/// A mail server on 127.0.0.1 that runs [script] for each connection.
class MailServerScript {
  MailServerScript._(this._close, this.port);

  static Future<MailServerScript> start(
    Future<void> Function(Conn c) script, {
    SecurityContext? tls,
  }) async {
    Future<void> serve(Socket s) async {
      final c = Conn(s);
      try {
        await script(c);
      } finally {
        await s.close();
      }
    }

    if (tls != null) {
      final server = await SecureServerSocket.bind('127.0.0.1', 0, tls);
      server.listen(serve);
      return MailServerScript._(server.close, server.port);
    }
    final server = await ServerSocket.bind('127.0.0.1', 0);
    server.listen(serve);
    return MailServerScript._(server.close, server.port);
  }

  final Future<Object?> Function() _close;
  final int port;

  Future<void> close() => _close();
}

/// SMTP (RFC 5321) as far as a send needs; [log] has every command.
Future<void> Function(Conn) smtp(
  List<String> log, {
  List<String>? data,
  String startTls = '454 TLS not available right now',
}) => (c) async {
  c.send('220 fake ESMTP');
  while (true) {
    final l = await c.line();
    if (l == null) return;
    log.add(l);
    final cmd = l.split(' ').first.toUpperCase();
    switch (cmd) {
      case 'EHLO':
        c.send('250-fake\r\n250-AUTH PLAIN\r\n250 STARTTLS');
      case 'STARTTLS':
        c.send(startTls);
      case 'AUTH':
        if (l.split(' ').length == 2) {
          c.send('334 ');
          log.add((await c.line())!);
        }
        c.send('235 2.7.0 accepted');
      case 'DATA':
        c.send('354 go ahead');
        final lines = <String>[];
        while (true) {
          final d = (await c.line())!;
          if (d == '.') break;
          lines.add(d);
        }
        data?.addAll(lines);
        c.send('250 2.0.0 queued');
      case 'QUIT':
        c.send('221 bye');
        return;
      default:
        c.send('250 ok');
    }
  }
};

/// IMAP (RFC 3501) as far as a Sent copy and a search need.
Future<void> Function(Conn) imap(
  List<String> log, {
  List<String> boxes = const [r'(\HasNoChildren \Sent) "/" "Sent Items"'],
  bool found = true,
  List<List<int>>? appended,
}) => (c) async {
  c.send('* OK [CAPABILITY IMAP4rev1 STARTTLS] fake ready');
  while (true) {
    final l = await c.line();
    if (l == null) return;
    log.add(l);
    final parts = l.split(' ');
    final tag = parts[0];
    final cmd = parts.length > 1 ? parts[1].toUpperCase() : '';
    switch (cmd) {
      case 'CAPABILITY':
        c.send('* CAPABILITY IMAP4rev1 STARTTLS\r\n$tag OK done');
      case 'STARTTLS':
        c.send('$tag NO TLS not available right now');
      case 'LIST':
        for (final b in [r'(\HasNoChildren) "/" "INBOX"', ...boxes]) {
          c.send('* LIST $b');
        }
        c.send('$tag OK done');
      case 'APPEND':
        final n = int.parse(RegExp(r'\{(\d+)\}$').firstMatch(l)!.group(1)!);
        c.send('+ go ahead');
        appended?.add(await c.take(n));
        await c.line(); // the command's end, after the literal
        c.send('$tag OK [APPENDUID 1 1] done');
      case 'SELECT':
      case 'EXAMINE':
        c.send(
          '* 1 EXISTS\r\n* 0 RECENT\r\n* FLAGS (\\Seen)\r\n'
          '* OK [UIDVALIDITY 1] ok\r\n$tag OK [READ-WRITE] done',
        );
      case 'SEARCH':
        c.send('* SEARCH${found ? ' 1' : ''}\r\n$tag OK done');
      case 'LOGOUT':
        c.send('* BYE\r\n$tag OK done');
        return;
      default:
        c.send('$tag OK done');
    }
  }
};

EmailAccount account({
  MailServer? smtp,
  MailServer? imap,
  String username = '',
}) => EmailAccount(
  provider: EmailProvider.imap,
  address: 'me@example.org',
  username: username,
  smtp: smtp,
  imap: imap,
);

MimeMessage message() => MessageBuilder.buildSimpleTextMessage(
  MailAddress(null, 'me@example.org'),
  [MailAddress(null, 'jeff@example.com')],
  'The budget numbers',
  subject: 'Budget',
);

void main() {
  late SecurityContext serverTls;
  const transport = EnoughMailTransport();

  setUpAll(() {
    final crt = File('test/fixtures/mail_server.crt').readAsBytesSync();
    final key = File('test/fixtures/mail_server.key').readAsBytesSync();
    serverTls = SecurityContext()
      ..useCertificateChainBytes(crt)
      ..usePrivateKeyBytes(key);
    // The client trusts the test certificate, here and nowhere else.
    SecurityContext.defaultContext.setTrustedCertificatesBytes(crt);
  });

  group('SMTP', () {
    test(
      'sends over TLS: logs in, then the envelope and the message',
      () async {
        final log = <String>[];
        final data = <String>[];
        final server = await MailServerScript.start(
          smtp(log, data: data),
          tls: serverTls,
        );
        addTearDown(server.close);
        await transport.send(
          account(
            smtp: MailServer(host: '127.0.0.1', port: server.port),
          ),
          'app-password',
          message(),
          [
            MailAddress(null, 'jeff@example.com'),
            MailAddress(null, 'hidden@example.com'),
          ],
        );
        final auth = log.firstWhere((l) => l.startsWith('AUTH PLAIN'));
        final plain = auth.split(' ').length == 3
            ? auth.split(' ')[2]
            : log[log.indexOf(auth) + 1];
        expect(
          utf8.decode(base64.decode(plain)),
          'me@example.org\u0000me@example.org\u0000app-password',
          reason: 'no username: the address is the login',
        );
        expect(log, contains(startsWith('MAIL FROM:<me@example.org>')));
        expect(log, contains(startsWith('RCPT TO:<jeff@example.com>')));
        expect(
          log,
          contains(startsWith('RCPT TO:<hidden@example.com>')),
          reason: 'Bcc travels on the envelope only',
        );
        expect(data, contains('Subject: Budget'));
        expect(log.last, 'QUIT');
      },
    );

    test('a separate login is used when there is one', () async {
      final log = <String>[];
      final server = await MailServerScript.start(smtp(log), tls: serverTls);
      addTearDown(server.close);
      await transport.send(
        account(
          smtp: MailServer(host: '127.0.0.1', port: server.port),
          username: 'me',
        ),
        'pw',
        message(),
        [MailAddress(null, 'jeff@example.com')],
      );
      final auth = log.firstWhere((l) => l.startsWith('AUTH PLAIN'));
      final plain = auth.split(' ').length == 3
          ? auth.split(' ')[2]
          : log[log.indexOf(auth) + 1];
      expect(utf8.decode(base64.decode(plain)), 'me\u0000me\u0000pw');
    });

    test('STARTTLS the server refuses: nothing is sent in the clear', () async {
      final log = <String>[];
      final server = await MailServerScript.start(smtp(log));
      addTearDown(server.close);
      await expectLater(
        transport.send(
          account(
            smtp: MailServer(
              host: '127.0.0.1',
              port: server.port,
              security: MailSecurity.starttls,
            ),
          ),
          'pw',
          message(),
          [MailAddress(null, 'jeff@example.com')],
        ),
        throwsA(anything),
      );
      expect(log, contains('STARTTLS'));
      expect(log.where((l) => l.startsWith('AUTH')), isEmpty);
      expect(log.where((l) => l.startsWith('MAIL')), isEmpty);
    });

    test('an account without an SMTP server', () async {
      await expectLater(
        transport.send(account(), 'pw', message(), const []),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'me@example.org has no SMTP server',
          ),
        ),
      );
    });
  });

  group('IMAP', () {
    Future<(MailServer, List<String>)> serve({
      List<String>? boxes,
      bool found = true,
      List<List<int>>? appended,
    }) async {
      final log = <String>[];
      final server = await MailServerScript.start(
        imap(
          log,
          boxes: boxes ?? const [r'(\HasNoChildren \Sent) "/" "Sent Items"'],
          found: found,
          appended: appended,
        ),
        tls: serverTls,
      );
      addTearDown(server.close);
      return (MailServer(host: '127.0.0.1', port: server.port), log);
    }

    test('a copy goes to the folder marked Sent, already read', () async {
      final appended = <List<int>>[];
      final (s, log) = await serve(appended: appended);
      await transport.appendToSent(account(imap: s), 'pw', message());
      expect(log, contains(contains('LOGIN "me@example.org" "pw"')));
      final append = log.firstWhere((l) => l.contains('APPEND'));
      expect(append, contains('"Sent Items"'));
      expect(append, contains(r'(\Seen)'));
      expect(utf8.decode(appended.single), contains('Subject: Budget'));
      expect(log.last, endsWith('LOGOUT'));
    });

    test('without a Sent flag, the folder called Sent', () async {
      final (s, log) = await serve(
        boxes: const [r'(\HasNoChildren) "/" "Archive"', r'() "/" "Sent"'],
      );
      await transport.appendToSent(
        account(imap: s, username: 'me'),
        'pw',
        message(),
      );
      expect(log, contains(contains('LOGIN "me" "pw"')));
      expect(log.firstWhere((l) => l.contains('APPEND')), contains('Sent'));
    });

    test('no Sent folder at all', () async {
      final (s, _) = await serve(boxes: const [r'() "/" "Archive"']);
      await expectLater(
        transport.appendToSent(account(imap: s), 'pw', message()),
        throwsA(
          isA<StateError>().having((e) => e.message, 'm', 'no Sent folder'),
        ),
      );
    });

    test('looks in Sent for the message, by its ID', () async {
      final (s, log) = await serve();
      expect(await transport.inSent(account(imap: s), 'pw', '<a"b@x>'), true);
      final search = log.firstWhere((l) => l.contains('SEARCH'));
      expect(
        search,
        contains('HEADER Message-ID "<ab@x>"'),
        reason: "the ID's own quotes can't end the search's",
      );
      expect(log, contains(contains('SELECT')));

      final (s2, _) = await serve(found: false);
      expect(await transport.inSent(account(imap: s2), 'pw', '<c@x>'), false);
    });

    test('STARTTLS the server refuses: no login in the clear', () async {
      final log = <String>[];
      final server = await MailServerScript.start(imap(log));
      addTearDown(server.close);
      await expectLater(
        transport.inSent(
          account(
            imap: MailServer(
              host: '127.0.0.1',
              port: server.port,
              security: MailSecurity.starttls,
            ),
          ),
          'pw',
          '<c@x>',
        ),
        throwsA(anything),
      );
      expect(log, contains(contains('STARTTLS')));
      expect(log.where((l) => l.contains('LOGIN')), isEmpty);
    });

    test('an account without an IMAP server', () async {
      await expectLater(
        transport.inSent(account(), 'pw', '<c@x>'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'me@example.org has no IMAP server',
          ),
        ),
      );
    });
  });
}
