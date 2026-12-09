// Sending (stage 4 §4.5): Gmail's API, Microsoft Graph, or SMTP with the
// Sent copy appended by IMAP. Each sorts its failures into ones that may
// work if tried again (RetryableError: a timeout, 429, 5xx, a sign-in that
// has to be renewed) and ones that won't.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:enough_mail/enough_mail.dart';
import 'package:http/http.dart' as http;

import '../../actions/connector.dart';
import '../oauth.dart';
import 'accounts.dart';
import 'mime.dart';

abstract interface class MailSender {
  /// Sends; returns {provider, message_id, ...} (ids, no content).
  Future<Map<String, Object?>> send(
    EmailAccount account,
    EmailContent content,
    String messageId,
  );

  /// Whether a message with this ID is already in Sent; null when this
  /// account can't tell (Gmail and Graph, without the scope to read mail).
  Future<bool?> alreadySent(EmailAccount account, String messageId);
}

/// The service refused it, and trying again won't change that.
class ServiceRefused implements Exception {
  const ServiceRefused(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A failure an HTTP status implies.
Exception httpFailure(String service, int status, String body) {
  String detail = '';
  try {
    final j = jsonDecode(body);
    if (j is Map) {
      final e = j['error'];
      detail = switch (e) {
        final Map<String, Object?> m => '${m['message'] ?? ''}',
        final String s => s,
        _ => '',
      };
    }
  } on FormatException {
    // Not JSON: the status says enough.
  }
  final why = detail.isEmpty ? 'HTTP $status' : '$detail (HTTP $status)';
  return status == 408 || status == 429 || status >= 500
      ? RetryableError('$service is busy or down: $why')
      : ServiceRefused('$service refused it: $why');
}

/// Calls an API with the account's token, renewing it once on a 401; every
/// failure to reach it is retryable. Calendar and tasks use it too.
Future<http.Response> authorized(
  EmailAccounts accounts,
  EmailAccount a,
  Future<http.Response> Function(String token) call,
) async {
  try {
    var r = await call(await accounts.accessToken(a));
    if (r.statusCode == 401) {
      r = await call(await accounts.accessToken(a, force: true));
    }
    return r;
  } on ReconnectNeeded catch (e) {
    // Retryable: once reconnected, trying again works.
    throw RetryableError('$e, then try again');
  } on OAuthFailed catch (e) {
    throw RetryableError('$e');
  } on SocketException catch (e) {
    throw RetryableError('No connection: ${e.message}');
  } on http.ClientException catch (e) {
    throw RetryableError('No connection: ${e.message}');
  } on TimeoutException {
    throw const RetryableError('It took too long');
  }
}

class GmailSender implements MailSender {
  GmailSender(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;

  static final _send = Uri.parse(
    'https://gmail.googleapis.com/gmail/v1/users/me/messages/send',
  );

  @override
  Future<Map<String, Object?>> send(
    EmailAccount a,
    EmailContent c,
    String messageId,
  ) async {
    final raw = base64Url
        .encode(
          utf8.encode(
            buildMessage(
              c,
              messageId: messageId,
              withBcc: true,
            ).renderMessage(),
          ),
        )
        .replaceAll('=', '');
    final r = await authorized(
      accounts,
      a,
      (token) => client
          .post(
            _send,
            headers: {
              'authorization': 'Bearer $token',
              'content-type': 'application/json',
            },
            body: jsonEncode({'raw': raw}),
          )
          .timeout(const Duration(seconds: 30)),
    );
    if (r.statusCode != 200) throw httpFailure('Gmail', r.statusCode, r.body);
    final j = jsonDecode(r.body) as Map<String, Object?>;
    return {
      'provider': 'gmail',
      'message_id': messageId,
      'gmail_id': j['id'],
      'thread_id': j['threadId'],
    };
  }

  @override
  Future<bool?> alreadySent(EmailAccount a, String messageId) async => null;
}

class GraphSender implements MailSender {
  GraphSender(this.client, this.accounts);

  final http.Client client;
  final EmailAccounts accounts;

  static final _send = Uri.parse(
    'https://graph.microsoft.com/v1.0/me/sendMail',
  );

  static List<Map<String, Object?>> _who(List<String> addresses) => [
    for (final a in addresses)
      {
        'emailAddress': {'address': a},
      },
  ];

  @override
  Future<Map<String, Object?>> send(
    EmailAccount a,
    EmailContent c,
    String messageId,
  ) async {
    final body = jsonEncode({
      'message': {
        'subject': c.subject,
        'body': {'contentType': 'HTML', 'content': safeHtml(c.fullMarkdown)},
        'toRecipients': _who(c.to),
        if (c.cc.isNotEmpty) 'ccRecipients': _who(c.cc),
        if (c.bcc.isNotEmpty) 'bccRecipients': _who(c.bcc),
        if (c.files.isNotEmpty)
          'attachments': [
            for (final f in c.files)
              {
                '@odata.type': '#microsoft.graph.fileAttachment',
                'name': f.name,
                'contentType': f.mediaType.text,
                'contentBytes': base64.encode(f.bytes),
              },
          ],
        // Graph sets its own Message-ID; this header carries ours.
        'internetMessageHeaders': [
          {'name': 'X-Micnote-Id', 'value': messageId},
        ],
      },
      'saveToSentItems': true,
    });
    final r = await authorized(
      accounts,
      a,
      (token) => client
          .post(
            _send,
            headers: {
              'authorization': 'Bearer $token',
              'content-type': 'application/json',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 30)),
    );
    if (r.statusCode != 202) {
      throw httpFailure('Outlook', r.statusCode, r.body);
    }
    return {'provider': 'outlook', 'message_id': messageId};
  }

  @override
  Future<bool?> alreadySent(EmailAccount a, String messageId) async => null;
}

/// SMTP and IMAP, behind an interface so the sender can be tested without a
/// mail server.
abstract interface class MailTransport {
  Future<void> send(
    EmailAccount a,
    String password,
    MimeMessage message,
    List<MailAddress> envelope,
  );
  Future<void> appendToSent(EmailAccount a, String password, MimeMessage m);
  Future<bool> inSent(EmailAccount a, String password, String messageId);
}

class SmtpSender implements MailSender {
  SmtpSender(this.transport, this.accounts);

  final MailTransport transport;
  final EmailAccounts accounts;

  static Future<T> _mapped<T>(String what, Future<T> Function() f) async {
    try {
      return await f();
    } on SmtpException catch (e) {
      final code = e.response.code ?? 0;
      // 4xx: try later (RFC 5321 §4.2.1); 5xx: it won't work.
      if (code >= 400 && code < 500) {
        throw RetryableError('$what: the server said try later (${e.message})');
      }
      throw ServiceRefused('$what: the server refused it (${e.message})');
    } on SocketException catch (e) {
      throw RetryableError('$what: no connection (${e.message})');
    } on TimeoutException {
      throw RetryableError('$what: it took too long');
    }
  }

  @override
  Future<Map<String, Object?>> send(
    EmailAccount a,
    EmailContent c,
    String messageId,
  ) async {
    final password = await accounts.password(a);
    final date = DateTime.now();
    await _mapped(
      'Sending',
      () => transport.send(
        a,
        password,
        buildMessage(c, messageId: messageId, withBcc: false, date: date),
        c.recipients,
      ),
    );
    // Sent, whatever happens next: a missing Sent copy doesn't undo it.
    var copied = true;
    try {
      await transport.appendToSent(
        a,
        password,
        buildMessage(c, messageId: messageId, withBcc: true, date: date),
      );
    } on Object {
      copied = false;
    }
    return {'provider': 'smtp', 'message_id': messageId, 'sent_copy': copied};
  }

  @override
  Future<bool?> alreadySent(EmailAccount a, String messageId) async {
    try {
      return await transport.inSent(a, await accounts.password(a), messageId);
    } on Object {
      return null; // can't tell
    }
  }
}

/// The real SMTP and IMAP, with enough_mail. Tested against a scripted
/// server (test/mail_transport_test.dart); a real one is still to try.
class EnoughMailTransport implements MailTransport {
  // Only ever made as a const, at compile time: no line runs at run time.
  const EnoughMailTransport(); // coverage:ignore-line

  static const _timeout = Duration(seconds: 30);

  @override
  Future<void> send(
    EmailAccount a,
    String password,
    MimeMessage message,
    List<MailAddress> envelope,
  ) async {
    final s = a.smtp ?? (throw StateError('${a.address} has no SMTP server'));
    final client = SmtpClient('micnote.local');
    try {
      await client.connectToServer(
        s.host,
        s.port,
        isSecure: s.security == MailSecurity.tls,
        timeout: _timeout,
      );
      await client.ehlo();
      if (s.security == MailSecurity.starttls) {
        await client.startTls();
      }
      await client.authenticate(
        a.username.isEmpty ? a.address : a.username,
        password,
        AuthMechanism.plain,
      );
      await client.sendMessage(
        message,
        from: MailAddress(null, a.address),
        recipients: envelope,
      );
      await client.quit();
    } finally {
      await client.disconnect();
    }
  }

  Future<T> _imap<T>(
    EmailAccount a,
    String password,
    Future<T> Function(ImapClient c, Mailbox sent) f,
  ) async {
    final s = a.imap ?? (throw StateError('${a.address} has no IMAP server'));
    final client = ImapClient();
    try {
      await client.connectToServer(
        s.host,
        s.port,
        isSecure: s.security == MailSecurity.tls,
        timeout: _timeout,
      );
      if (s.security == MailSecurity.starttls) await client.startTls();
      await client.login(a.username.isEmpty ? a.address : a.username, password);
      final boxes = await client.listMailboxes();
      final sent = boxes.firstWhere(
        (b) => b.isSent,
        orElse: () => boxes.firstWhere(
          (b) => b.name.toLowerCase() == 'sent',
          orElse: () => throw StateError('no Sent folder'),
        ),
      );
      final result = await f(client, sent);
      await client.logout();
      return result;
    } finally {
      await client.disconnect();
    }
  }

  @override
  Future<void> appendToSent(EmailAccount a, String password, MimeMessage m) =>
      _imap(a, password, (c, sent) async {
        await c.appendMessage(m, targetMailbox: sent, flags: [r'\Seen']);
      });

  @override
  Future<bool> inSent(EmailAccount a, String password, String messageId) =>
      _imap(a, password, (c, sent) async {
        await c.selectMailbox(sent);
        // RFC 3501 SEARCH HEADER; the ID in quotes, its own quotes removed.
        final id = messageId.replaceAll('"', '');
        final r = await c.searchMessages(
          searchCriteria: 'HEADER Message-ID "$id"',
        );
        return r.matchingSequence?.isNotEmpty ?? false;
      });
}
