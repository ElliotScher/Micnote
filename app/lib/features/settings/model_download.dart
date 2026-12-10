// Downloading a model the manifest names (stage 5b §4.4), into the folder
// the core reads models from. The file arrives as `<file>.part`, hashed as
// it comes; it becomes `<file>` only once its size and SHA-256 match the
// manifest, so the core never sees a partial or tampered model. A download
// that stops (cancelled, or the network dropped) keeps its `.part`, and the
// next one asks the server for the rest (an HTTP Range request), after
// hashing what's already there.
//
// Here in Dart rather than in the core: the app already speaks HTTPS through
// the OS on every platform, while the core's HTTPS client (libcurl) isn't in
// the app's build and holds whole responses in memory.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// What the manifest says about one model (models.list@1's fields).
class ModelFile {
  const ModelFile({
    required this.id,
    required this.file,
    required this.url,
    required this.sha256,
    required this.bytes,
  });

  factory ModelFile.fromJson(Map<String, Object?> m) => ModelFile(
    id: m['id'] as String,
    file: m['file'] as String,
    url: m['url'] as String,
    sha256: m['sha256'] as String,
    bytes: m['bytes'] as int,
  );

  final String id;
  final String file;
  final String url;
  final String sha256;
  final int bytes;
}

/// Why a download didn't finish, in words for the user.
class DownloadError implements Exception {
  const DownloadError(this.message);

  final String message;

  @override
  String toString() => message;
}

class ModelDownloader {
  ModelDownloader(this._client, this._dir);

  final http.Client _client;
  final String _dir;

  /// Downloads [m], or the rest of it. [onProgress] gets the bytes there so
  /// far; [cancelled] is asked as each piece arrives. Returns true once the
  /// verified file is in place, false if cancelled (the `.part` stays, to
  /// resume); throws [DownloadError] otherwise.
  Future<bool> download(
    ModelFile m, {
    void Function(int have, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    await Directory(_dir).create(recursive: true);
    final target = File('$_dir${Platform.pathSeparator}${m.file}');
    final part = File('${target.path}.part');
    var have = await part.exists() ? await part.length() : 0;
    if (have > m.bytes) {
      await part.delete(); // not this model, or a newer one with the name
      have = 0;
    }

    var sink = _Digest();
    var hasher = sha256.startChunkedConversion(sink);
    if (have > 0) {
      await for (final chunk in part.openRead()) {
        hasher.add(chunk);
      }
    }
    onProgress?.call(have, m.bytes);

    if (have < m.bytes) {
      final request = http.Request('GET', Uri.parse(m.url));
      if (have > 0) request.headers['range'] = 'bytes=$have-';
      final http.StreamedResponse response;
      try {
        response = await _client.send(request);
      } on Exception catch (e) {
        throw DownloadError("couldn't reach the server ($e); try again");
      }
      switch (response.statusCode) {
        case 206 when have > 0:
          break; // the rest, after what's here
        case 200:
          // The whole file: from the start, whatever was here.
          have = 0;
          sink = _Digest();
          hasher = sha256.startChunkedConversion(sink);
        default:
          throw DownloadError(
            'the server answered ${response.statusCode}; try again later',
          );
      }
      final out = part.openWrite(
        mode: have > 0 ? FileMode.writeOnlyAppend : FileMode.writeOnly,
      );
      try {
        await for (final chunk in response.stream) {
          if (cancelled?.call() ?? false) return false;
          have += chunk.length;
          if (have > m.bytes) {
            throw const DownloadError(
              'the server sent more than the model should be; nothing kept',
            );
          }
          out.add(chunk);
          hasher.add(chunk);
          onProgress?.call(have, m.bytes);
        }
      } on DownloadError {
        await out.close();
        await part.delete();
        rethrow;
      } on Exception catch (e) {
        await out.close();
        throw DownloadError(
          'the download stopped ($e); try again to carry on from there',
        );
      } finally {
        await out.close();
      }
      if (have < m.bytes) {
        throw const DownloadError(
          'the download stopped early; try again to carry on from there',
        );
      }
    }
    hasher.close();
    return _finish(m, sink, part, target);
  }

  /// Copies a file the user already has (from another computer, say) into
  /// place as [m], if it is that model: the same size and SHA-256. Returns
  /// false if cancelled; throws [DownloadError] if it isn't the model.
  Future<bool> copyFrom(
    ModelFile m,
    String path, {
    void Function(int have, int total)? onProgress,
    bool Function()? cancelled,
  }) async {
    final from = File(path);
    final size = await from.length();
    if (size != m.bytes) {
      throw DownloadError(
        "that file is $size bytes, and this model is ${m.bytes}: it isn't "
        'this model',
      );
    }
    await Directory(_dir).create(recursive: true);
    final target = File('$_dir${Platform.pathSeparator}${m.file}');
    final part = File('${target.path}.part');
    final sink = _Digest();
    final hasher = sha256.startChunkedConversion(sink);
    final out = part.openWrite();
    var have = 0;
    try {
      await for (final chunk in from.openRead()) {
        if (cancelled?.call() ?? false) {
          await out.close();
          await part.delete(); // a copy can just start again
          return false;
        }
        out.add(chunk);
        hasher.add(chunk);
        have += chunk.length;
        onProgress?.call(have, m.bytes);
      }
    } finally {
      await out.close();
    }
    hasher.close();
    return _finish(m, sink, part, target);
  }

  // The SHA-256 decides: the model goes in place, or the .part goes.
  Future<bool> _finish(
    ModelFile m,
    _Digest sink,
    File part,
    File target,
  ) async {
    if ('${sink.value}' != m.sha256.toLowerCase()) {
      await part.delete();
      throw const DownloadError(
        "the file didn't match its checksum, so it was deleted; try again",
      );
    }
    // A file of the wrong size may be there; Windows won't rename over it.
    if (await target.exists()) await target.delete();
    await part.rename(target.path);
    return true;
  }
}

class _Digest implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
