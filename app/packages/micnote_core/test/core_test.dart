// MicnoteCore against the real libmicnote (built by hook/build.dart).
import 'dart:io';
import 'dart:typed_data';

import 'package:micnote_core/micnote_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('micnote-core-test-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('opens, making and saving the database key the first time', () async {
    final store = MemorySecretStore();
    final core = await MicnoteCore.open(dataDir: dir.path, secrets: store);
    expect(store.values['db_key'], hasLength(32));
    expect(await core.call('recordings.list@1'), {'recordings': <Object?>[]});
    await core.call('settings.set@1', {'key': 'language', 'value': 'en'});
    await core.close();

    // Reopened with what was saved: the setting is still there.
    final again = await MicnoteCore.open(dataDir: dir.path, secrets: store);
    expect(
      (await again.call('settings.get@1', {'key': 'language'}))['value'],
      'en',
    );
    await again.close();
  });

  test('errors come back as CoreException', () async {
    final core = await MicnoteCore.open(
      dataDir: dir.path,
      secrets: MemorySecretStore(),
    );
    await expectLater(
      core.call('no.such@1'),
      throwsA(
        isA<CoreException>().having((e) => e.code, 'code', 'unknown_method'),
      ),
    );
    await expectLater(
      core.call('recordings.get@1', {'id': 42}),
      throwsA(
        isA<CoreException>()
            .having((e) => e.status, 'status', CoreStatus.notFound)
            .having((e) => e.code, 'code', 'not_found'),
      ),
    );
    await expectLater(
      core.submit('sync.run@1', {}),
      throwsA(
        isA<CoreException>().having((e) => e.code, 'code', 'invalid_params'),
      ),
    );
    expect(core.cancel(987654), isFalse);
    await core.close();
    expect(() => core.call('recordings.list@1'), throwsStateError);
    await core.close(); // twice is fine
  });

  test(
    'events from jobs arrive on the stream, from the core\'s threads',
    () async {
      final core = await MicnoteCore.open(
        dataDir: dir.path,
        secrets: MemorySecretStore(),
      );
      final job = await core.submit('sync.run@1', {
        'usb': '/dev/micnote-nowhere',
      });
      expect(job, greaterThan(0));
      final ended = await core.events
          .firstWhere(
            (e) =>
                e['job'] == job &&
                (e['type'] == 'job.failed' || e['type'] == 'job.done'),
          )
          .timeout(const Duration(seconds: 20));
      expect(ended['type'], 'job.failed', reason: 'there is no puck there');
      expect(core.cancel(job), isFalse, reason: 'it already ended');
      await core.close();
    },
  );

  test('a wrong database key is refused', () async {
    final store = MemorySecretStore();
    await (await MicnoteCore.open(dataDir: dir.path, secrets: store)).close();
    // Not the key the database was made with.
    store.values['db_key'] = Uint8List(32);
    await expectLater(
      MicnoteCore.open(dataDir: dir.path, secrets: store),
      throwsA(
        isA<CoreException>().having(
          (e) => e.status,
          'status',
          CoreStatus.crypto,
        ),
      ),
    );
  });

  test('a new database key is 32 random bytes', () {
    final a = MicnoteCore.newDbKey();
    expect(a, hasLength(32));
    expect(a, isNot(MicnoteCore.newDbKey()));
  });
}
