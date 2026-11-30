// The message itself (stage 4 §4.5): RFC 5322 with a text part and an HTML
// part rendered from the draft's markdown (multipart/alternative), and a
// Message-ID made from the action's idempotency key, so a retry can be
// recognised in Sent.
//
// The HTML is made safe here, whoever wrote the markdown (the planner's
// draft may carry injected text): raw HTML can't get through (`<` and `&`
// are escaped before parsing), links are kept only for http, https and
// mailto, and images are dropped (no tracking pixels, nothing loaded).
import 'dart:typed_data';

import 'package:enough_mail/enough_mail.dart';
import 'package:markdown/markdown.dart' as md;

class EmailContent {
  const EmailContent({
    required this.from,
    required this.to,
    this.cc = const [],
    this.bcc = const [],
    required this.subject,
    required this.bodyMarkdown,
    this.signature = '',
    this.files = const [],
  });

  final MailAddress from;
  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String bodyMarkdown;
  final String signature;

  /// The attachments, loaded and checked (attachments.dart).
  final List<FileToSend> files;

  EmailContent withFiles(List<FileToSend> files) => EmailContent(
    from: from,
    to: to,
    cc: cc,
    bcc: bcc,
    subject: subject,
    bodyMarkdown: bodyMarkdown,
    signature: signature,
    files: files,
  );

  /// Everyone it goes to, for an SMTP envelope.
  List<MailAddress> get recipients => [
    for (final a in [...to, ...cc, ...bcc]) MailAddress(null, a),
  ];

  /// The markdown as sent: the body, then the signature after "-- ".
  String get fullMarkdown => signature.trim().isEmpty
      ? bodyMarkdown
      : '$bodyMarkdown\n\n-- \n${signature.trim()}';
}

class FileToSend {
  const FileToSend(this.name, this.bytes);

  final String name;
  final Uint8List bytes;

  MediaType get mediaType => MediaType.guessFromFileName(name);
}

/// `<key@micnote.local>`: the same action always gets the same ID.
String messageIdFor(String idempotencyKey) => '<$idempotencyKey@micnote.local>';

const _safeSchemes = {'http', 'https', 'mailto'};

/// The markdown parsed and cleaned (see the top of this file): what both
/// the HTML part and the editor's preview are made from.
List<md.Node> safeNodes(String markdown) {
  final escaped = markdown.replaceAll('&', '&amp;').replaceAll('<', '&lt;');
  final doc = md.Document(
    extensionSet: md.ExtensionSet.gitHubFlavored,
    encodeHtml: true,
  );
  return _clean(doc.parse(escaped));
}

/// The markdown as safe HTML.
String safeHtml(String markdown) =>
    md.HtmlRenderer().render(safeNodes(markdown));

/// Code is escaped once more by the parser; undo the level this file added.
List<md.Node> _unescapeCode(List<md.Node> nodes) => [
  for (final n in nodes)
    n is md.Text
        ? md.Text(
            n.text
                .replaceAll('&amp;lt;', '&lt;')
                .replaceAll('&amp;amp;', '&amp;'),
          )
        : n,
];

List<md.Node> _clean(List<md.Node> nodes) => [
  for (final n in nodes)
    ...switch (n) {
      md.Element(tag: 'img') => const <md.Node>[],
      md.Element(tag: 'a') when !_safe(n.attributes['href']) => _clean(
        n.children ?? const [],
      ),
      md.Element(tag: 'code') => [
        md.Element('code', _unescapeCode(n.children ?? const []))
          ..attributes.addAll(n.attributes),
      ],
      md.Element() => [
        md.Element(n.tag, n.children == null ? null : _clean(n.children!))
          ..attributes.addAll(n.attributes),
      ],
      _ => [n],
    },
];

bool _safe(String? href) {
  // No href parses as no scheme: not safe.
  final uri = Uri.tryParse(href?.trim() ?? '');
  return uri != null && _safeSchemes.contains(uri.scheme.toLowerCase());
}

/// Plain text for the text part: the markdown as typed, which reads fine.
String plainText(String markdown) => markdown;

/// The message. `withBcc`: Gmail's API reads Bcc from the message and strips
/// it; for SMTP it goes on the envelope only (a Bcc header would show it to
/// everyone), and the Sent copy keeps it.
MimeMessage buildMessage(
  EmailContent c, {
  required String messageId,
  required bool withBcc,
  DateTime? date,
}) {
  final text = plainText(c.fullMarkdown);
  final html = safeHtml(c.fullMarkdown);
  // With files: multipart/mixed, the text and HTML first, then each file.
  final b = c.files.isEmpty
      ? MessageBuilder.prepareMultipartAlternativeMessage(
          plainText: text,
          htmlText: html,
        )
      : (MessageBuilder.prepareMultipartMixedMessage()
          ..addMultipartAlternative(plainText: text, htmlText: html));
  for (final f in c.files) {
    b.addBinary(f.bytes, f.mediaType, filename: f.name);
  }
  b
    ..from = [c.from]
    ..to = [for (final a in c.to) MailAddress(null, a)]
    ..cc = c.cc.isEmpty ? null : [for (final a in c.cc) MailAddress(null, a)]
    ..bcc = withBcc && c.bcc.isNotEmpty
        ? [for (final a in c.bcc) MailAddress(null, a)]
        : null
    ..subject = c.subject
    ..messageId = messageId
    ..date = date;
  return b.buildMimeMessage();
}
