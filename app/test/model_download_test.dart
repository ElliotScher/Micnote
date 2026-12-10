// Downloading a model (stage 5b §4.4) against a scripted server: whole,
// resumed with a Range request, a server that ignores the range, and every
// way it can go wrong, which must never leave a file the core would use.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:micnote/connectors/providers.dart';
import 'package:micnote/features/settings/model_download.dart';
import 'package:micnote/features/settings/model_downloads.dart';

final _content = List<int>.generate(1000, (i) => i % 251);
final _model = ModelFile(
  id: 'tiny',
  file: 'tiny.bin',
  url: 'https://models.example/tiny.bin',
  sha256: sha256.convert(_content).toString(),
  bytes: _content.length,
);

/// The server's answer: [body] in 100-byte pieces, with [status].
http.StreamedResponse _answer(List<int> body, {int status = 200}) {
  Stream<List<int>> pieces() async* {
    for (var i = 0; i < body.length; i += 100) {
      yield body.sublist(i, i + 100 > body.length ? body.length : i + 100);
    }
  }

  return http.StreamedResponse(pieces(), status);
}

void main() {
  late Directory dir;
  late File target;
  late File part;
  final ranges = <String?>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('micnote_models');
    target = File('${dir.path}/models/tiny.bin');
    part = File('${target.path}.part');
    ranges.clear();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  ModelDownloader downloader(
    FutureOr<http.StreamedResponse> Function(http.BaseRequest r) server,
  ) => ModelDownloader(
    MockClient.streaming((r, _) async {
      ranges.add(r.headers['range']);
      return server(r);
    }),
    '${dir.path}/models',
  );

  test('a whole download, checked and put in place', () async {
    final progress = <int>[];
    final done = await downloader((_) => _answer(_content))
        .download(_model, onProgress: (have, _) => progress.add(have));
    expect(done, isTrue);
    expect(target.readAsBytesSync(), _content);
    expect(part.existsSync(), isFalse);
    expect(progress.first, 0);
    expect(progress.last, 1000);
    expect(ranges, [null]);
  });

  test('a stopped one resumes from where it was', () async {
    part
      ..createSync(recursive: true)
      ..writeAsBytesSync(_content.sublist(0, 400));
    final done = await downloader(
      (_) => _answer(_content.sublist(400), status: 206),
    ).download(_model);
    expect(done, isTrue);
    expect(ranges, ['bytes=400-']);
    expect(target.readAsBytesSync(), _content);
  });

  test('a server that ignores the range sends it all: started over', () async {
    part
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(400, 9)); // not even the right bytes
    expect(await downloader((_) => _answer(_content)).download(_model), isTrue);
    expect(target.readAsBytesSync(), _content);
  });

  test('all of it already here: checked, no request', () async {
    part
      ..createSync(recursive: true)
      ..writeAsBytesSync(_content);
    // A file of the wrong size, left by hand: replaced.
    target.writeAsBytesSync([1, 2, 3]);
    expect(
      await downloader((_) => throw StateError('no')).download(_model),
      isTrue,
    );
    expect(ranges, isEmpty);
    expect(target.readAsBytesSync(), _content);
  });

  test('a .part bigger than the model is thrown away', () async {
    part
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(2000, 0));
    expect(await downloader((_) => _answer(_content)).download(_model), isTrue);
    expect(ranges, [null]);
  });

  test('a checksum that doesn\'t match: nothing kept', () async {
    final wrong = [..._content]..[500] ^= 1;
    await expectLater(
      downloader((_) => _answer(wrong)).download(_model),
      throwsA(
        isA<DownloadError>().having(
          (e) => e.toString(),
          'message',
          contains("didn't match its checksum"),
        ),
      ),
    );
    expect(target.existsSync(), isFalse);
    expect(part.existsSync(), isFalse);
  });

  test('more than the model should be: nothing kept', () async {
    await expectLater(
      downloader((_) => _answer([..._content, 1])).download(_model),
      throwsA(isA<DownloadError>()),
    );
    expect(part.existsSync(), isFalse);
  });

  test('stopping early keeps what came, to resume', () async {
    await expectLater(
      downloader((_) => _answer(_content.sublist(0, 600))).download(_model),
      throwsA(
        isA<DownloadError>().having(
          (e) => e.message,
          'message',
          contains('carry on'),
        ),
      ),
    );
    expect(part.lengthSync(), 600);
    expect(target.existsSync(), isFalse);
  });

  test('the connection breaking mid-way keeps what came', () async {
    Stream<List<int>> broken() async* {
      yield _content.sublist(0, 300);
      throw const SocketException('reset');
    }

    await expectLater(
      downloader((_) => http.StreamedResponse(broken(), 200)).download(_model),
      throwsA(
        isA<DownloadError>().having(
          (e) => e.message,
          'message',
          contains('the download stopped (SocketException'),
        ),
      ),
    );
    expect(part.lengthSync(), 300);
  });

  test('an error status, a 206 to a request without a range', () async {
    for (final status in [404, 206]) {
      await expectLater(
        downloader((_) => _answer(const [], status: status)).download(_model),
        throwsA(
          isA<DownloadError>().having(
            (e) => e.message,
            'message',
            'the server answered $status; try again later',
          ),
        ),
      );
    }
  });

  test('no server at all', () async {
    await expectLater(
      downloader((_) => throw http.ClientException('no route'))
          .download(_model),
      throwsA(
        isA<DownloadError>().having(
          (e) => e.message,
          'message',
          contains("couldn't reach the server"),
        ),
      ),
    );
  });

  test('cancelled: what came is kept, nothing put in place', () async {
    var pieces = 0;
    final done = await downloader((_) => _answer(_content)).download(
      _model,
      onProgress: (_, _) => pieces++,
      cancelled: () => pieces > 3,
    );
    expect(done, isFalse);
    expect(target.existsSync(), isFalse);
    expect(part.lengthSync(), 300);
  });

  test('from models.list@1', () {
    final m = ModelFile.fromJson({
      'id': 'a',
      'file': 'a.bin',
      'url': 'https://x/a.bin',
      'sha256': 'ab',
      'bytes': 3,
      'kind': 'asr',
    });
    expect(
      (m.id, m.file, m.url, m.sha256, m.bytes),
      ('a', 'a.bin', 'https://x/a.bin', 'ab', 3),
    );
  });

  test('the app\'s downloader uses its HTTP client', () async {
    final container = ProviderContainer(
      overrides: [
        httpClientProvider.overrideWithValue(
          MockClient((_) async => http.Response('', 404)),
        ),
      ],
    );
    addTearDown(container.dispose);
    final d = container.read(modelDownloaderProvider)('${dir.path}/m');
    await expectLater(d.download(_model), throwsA(isA<DownloadError>()));
  });

  group('a copy the user already has', () {
    File source(List<int> bytes) =>
        File('${dir.path}/from.bin')..writeAsBytesSync(bytes);

    test('the model: copied into place', () async {
      final progress = <int>[];
      final done = await downloader((_) => throw StateError('no network'))
          .copyFrom(
            _model,
            source(_content).path,
            onProgress: (have, _) => progress.add(have),
          );
      expect(done, isTrue);
      expect(target.readAsBytesSync(), _content);
      expect(progress.last, 1000);
      expect(ranges, isEmpty);
    });

    test('another size: not this model, nothing written', () async {
      await expectLater(
        downloader((_) => _answer(const []))
            .copyFrom(_model, source([1, 2, 3]).path),
        throwsA(
          isA<DownloadError>().having(
            (e) => e.message,
            'message',
            "that file is 3 bytes, and this model is 1000: it isn't this model",
          ),
        ),
      );
      expect(Directory('${dir.path}/models').existsSync(), isFalse);
    });

    test('the right size, other bytes: nothing kept', () async {
      await expectLater(
        downloader((_) => _answer(const []))
            .copyFrom(_model, source(List.filled(1000, 7)).path),
        throwsA(isA<DownloadError>()),
      );
      expect(target.existsSync(), isFalse);
      expect(part.existsSync(), isFalse);
    });

    test('cancelled: nothing kept', () async {
      expect(
        await downloader((_) => _answer(const []))
            .copyFrom(_model, source(_content).path, cancelled: () => true),
        isFalse,
      );
      expect(part.existsSync(), isFalse);
      expect(target.existsSync(), isFalse);
    });
  });
}
