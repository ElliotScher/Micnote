// Attachments (stage 4 PR 4; decided 2026-11-29: in the draft, user-only).
// Attaching a file records its name, path, size and SHA-256 in the draft,
// so the confirmed revision names exactly which bytes go. At sending, a file
// whose hash no longer matches (edited, replaced, gone) is refused: the user
// confirmed the file as it was. The planner never fills this field.
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'accounts.dart';

class Attachment {
  const Attachment({
    required this.name,
    required this.path,
    required this.size,
    required this.sha256,
  });

  factory Attachment.fromJson(Map<String, Object?> j) => Attachment(
    name: j['name'] as String,
    path: j['path'] as String,
    size: j['size'] as int,
    sha256: j['sha256'] as String,
  );

  final String name;
  final String path;
  final int size;
  final String sha256;

  Map<String, Object?> toJson() => {
    'name': name,
    'path': path,
    'size': size,
    'sha256': sha256,
  };
}

/// A file as attached now: its size and hash, read in pieces.
Future<Attachment> describeFile(String path) async {
  final file = File(path);
  final digest = await sha256.bind(file.openRead()).first;
  return Attachment(
    name: file.uri.pathSegments.last,
    path: path,
    size: await file.length(),
    sha256: '$digest',
  );
}

/// What attaching found wrong: changed, or gone.
class AttachmentChanged implements Exception {
  const AttachmentChanged(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The bytes to send, checked against the hash in the confirmed draft.
Future<Uint8List> loadAttachment(Attachment a) async {
  final file = File(a.path);
  if (!await file.exists()) {
    throw AttachmentChanged(
      '${a.name} is no longer at ${a.path}: attach it again.',
    );
  }
  final bytes = await file.readAsBytes();
  if ('${sha256.convert(bytes)}' != a.sha256) {
    throw AttachmentChanged(
      '${a.name} has changed since it was attached: attach it again.',
    );
  }
  return bytes;
}

List<Attachment> attachmentsIn(Map<String, Object?> params) => [
  for (final a in (params['attachments'] as List<Object?>? ?? const []))
    if (a is Map<String, Object?>) Attachment.fromJson(a),
];

/// How much each way of sending takes in all. Gmail and most SMTP servers
/// take 25 MB; Graph's sendMail carries files inline only up to about 3 MB
/// (more needs an upload session, not built).
int attachmentLimit(EmailProvider p) => switch (p) {
  EmailProvider.outlook => 3 * 1024 * 1024,
  _ => 25 * 1024 * 1024,
};

String sizeLabel(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(0)} KB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
