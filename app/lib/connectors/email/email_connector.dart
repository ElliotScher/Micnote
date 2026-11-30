// The email connector (stage 4 §4.5): send_email from a connected account,
// after a 10 s send window with Undo. Sent mail can't be recalled, so there
// is no undo once it's gone.
import 'dart:io';
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart' show MailAddress;
import 'package:file_selector/file_selector.dart' as fs;
import 'package:flutter/material.dart';

import '../../actions/action.dart';
import '../../actions/connector.dart';
import 'accounts.dart';
import 'attachments.dart';
import 'contacts.dart';
import 'email_editor.dart';
import 'mime.dart';
import 'senders.dart';

final _address = RegExp(
  r'^[^\s@<>",;()\[\]]+@[^\s@<>",;()\[\]]+\.[^\s@<>",;()\[\]]+$',
);

bool isEmailAddress(String s) => _address.hasMatch(s.trim());

/// Picks files to attach: their paths (tests replace it).
typedef PickFiles = Future<List<String>> Function();

Future<List<String>> pickWithDialog() async => [
  for (final f in await fs.openFiles()) f.path,
];

class EmailConnector implements Connector {
  EmailConnector({
    required this.accounts,
    required this.contacts,
    required this.senders,
    this.pickFiles = pickWithDialog,
  });

  final PickFiles pickFiles;

  final EmailAccounts accounts;
  final ContactSearch contacts;
  final Map<EmailProvider, MailSender> senders;

  static const window = Duration(seconds: 10);

  @override
  String get id => 'email';

  /// Built into the core (core/src/planner/connectors/email.json).
  @override
  Map<String, Object?>? get definition => null;

  @override
  Map<String, Fetcher> get fetchers => {
    'contacts.lookup': (item) async {
      final said = '${item['said'] ?? ''} ${item['text'] ?? ''}';
      final found = <String, Map<String, Object?>>{};
      for (final name in namesIn(said)) {
        for (final c in await contacts.search(name)) {
          found.putIfAbsent(c.emails.first, c.toJson);
        }
      }
      return found.values.toList();
    },
    'email.accounts': (_) async => [
      for (final a in await accounts.list())
        {'id': a.id, 'address': a.address, 'label': a.label},
    ],
  };

  @override
  Duration? sendWindow(String type) => type == 'send_email' ? window : null;

  @override
  Widget? editor(
    ActionView action,
    ValueChanged<Map<String, Object?>> onParamsChanged,
  ) => EmailEditor(action: action, connector: this, onChanged: onParamsChanged);

  static List<String> _list(Object? v) =>
      v is List ? [for (final e in v) '$e'.trim()] : const [];

  @override
  Future<List<FieldError>> validate(ActionView a) async {
    final p = a.params;
    final errors = <FieldError>[];
    final account = await accounts.find(p['account_id'] as String?);
    if (account == null) {
      errors.add(
        (await accounts.list()).isEmpty
            ? const FieldError('account_id', 'Connect an email account first.')
            : const FieldError('account_id', "That account isn't connected."),
      );
    }
    final to = _list(p['to']);
    if (to.isEmpty) errors.add(const FieldError('to', 'Add a recipient.'));
    for (final key in ['to', 'cc', 'bcc']) {
      for (final addr in _list(p[key])) {
        if (!isEmailAddress(addr)) {
          errors.add(FieldError(key, '"$addr" isn\'t an email address.'));
        }
      }
    }
    if ('${p['subject'] ?? ''}'.trim().isEmpty) {
      errors.add(const FieldError('subject', 'Add a subject.'));
    }
    if ('${p['body_markdown'] ?? ''}'.trim().isEmpty) {
      errors.add(const FieldError('body_markdown', 'Write the message.'));
    }
    final files = attachmentsIn(p);
    if (account != null && files.isNotEmpty) {
      final total = files.fold(0, (n, f) => n + f.size);
      final limit = attachmentLimit(account.provider);
      if (total > limit) {
        errors.add(
          FieldError(
            'attachments',
            'The files come to ${sizeLabel(total)}; '
                '${account.provider.name} takes ${sizeLabel(limit)}.',
          ),
        );
      }
    }
    return errors;
  }

  /// Recipients none of the accounts' contacts has (a check, not a block).
  Future<List<String>> unknownRecipients(List<String> addresses) async {
    final unknown = <String>[];
    for (final a in addresses) {
      final hits = await contacts.search(a, limit: 5);
      final known = hits.any(
        (c) => c.emails.any((e) => e.toLowerCase() == a.toLowerCase()),
      );
      if (!known) unknown.add(a);
    }
    return unknown;
  }

  @override
  Future<ConfirmPreview> preview(ActionView a) async {
    final p = a.params;
    final account = await accounts.find(p['account_id'] as String?);
    final to = _list(p['to']);
    final cc = _list(p['cc']);
    final bcc = _list(p['bcc']);
    final content = _content(account, p);
    final unknown = await unknownRecipients([...to, ...cc, ...bcc]);
    return ConfirmPreview(
      headline:
          'Send an email from ${account?.address ?? '(no account)'} '
          'to ${to.join(', ')}',
      body: _Rendered(
        to: to,
        cc: cc,
        bcc: bcc,
        subject: '${p['subject'] ?? ''}',
        text: content?.fullMarkdown ?? '${p['body_markdown'] ?? ''}',
        files: attachmentsIn(p),
      ),
      warnings: [
        for (final u in unknown) '$u is not in your contacts.',
        if (attachmentsIn(p) case final files when files.isNotEmpty)
          'Attached: ${[for (final f in files) '${f.name} (${sizeLabel(f.size)})'].join(', ')}.',
        if (bcc.isNotEmpty)
          'Bcc: ${bcc.join(', ')} get a copy the others don\'t see.',
      ],
    );
  }

  EmailContent? _content(EmailAccount? account, Map<String, Object?> p) =>
      account == null
      ? null
      : EmailContent(
          from: MailAddress(
            account.name.isEmpty ? null : account.name,
            account.address,
          ),
          to: _list(p['to']),
          cc: _list(p['cc']),
          bcc: _list(p['bcc']),
          subject: '${p['subject'] ?? ''}',
          bodyMarkdown: '${p['body_markdown'] ?? ''}',
          signature: account.signature,
        );

  @override
  Future<ExecutionResult> execute(ActionView a, {bool retry = false}) async {
    final account = await accounts.find(a.params['account_id'] as String?);
    final content = _content(account, a.params);
    if (account == null || content == null) {
      throw StateError("The sending account isn't connected.");
    }
    final sender =
        senders[account.provider] ??
        (throw StateError('No way to send from ${account.provider.name}'));
    // The files as confirmed, or not at all.
    final files = [
      for (final f in attachmentsIn(a.params))
        FileToSend(f.name, await _load(f)),
    ];
    final id = messageIdFor(a.idempotencyKey);
    // An earlier run may have sent it: look first, where the account can.
    if (retry && await sender.alreadySent(account, id) == true) {
      return ExecutionResult({
        'provider': account.provider.name,
        'message_id': id,
        'already_sent': true,
      });
    }
    return ExecutionResult(
      await sender.send(account, content.withFiles(files), id),
    );
  }

  static Future<Uint8List> _load(Attachment f) async {
    try {
      return await loadAttachment(f);
    } on AttachmentChanged catch (e) {
      throw ServiceRefused('$e');
    } on FileSystemException catch (e) {
      throw ServiceRefused("${f.name} can't be read: ${e.message}");
    }
  }

  @override
  bool canUndo(String type) => false;

  @override
  Future<void> undo(ActionView a, Map<String, Object?> result) async =>
      throw StateError("Sent email can't be recalled.");
}

class _Rendered extends StatelessWidget {
  const _Rendered({
    required this.to,
    required this.cc,
    required this.bcc,
    required this.subject,
    required this.text,
    this.files = const [],
  });

  final List<Attachment> files;

  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('To: ${to.join(', ')}'),
        if (cc.isNotEmpty) Text('Cc: ${cc.join(', ')}'),
        if (bcc.isNotEmpty) Text('Bcc: ${bcc.join(', ')}'),
        Text('Subject: $subject', style: t.titleSmall),
        const Divider(),
        SelectableText(text),
        if (files.isNotEmpty) const Divider(),
        for (final f in files)
          Row(
            children: [
              const Icon(Icons.attach_file, size: 16),
              const SizedBox(width: 4),
              Flexible(child: Text('${f.name} (${sizeLabel(f.size)})')),
            ],
          ),
      ],
    );
  }
}
