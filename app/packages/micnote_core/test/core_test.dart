// MicnoteCore against the real libmicnote (built by hook/build.dart).
import 'dart:async';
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

  test(
    'a secret the core changed is saved; a failure arrives as an error',
    () async {
      final store = SavingStore();
      final core = await MicnoteCore.open(dataDir: dir.path, secrets: store);
      final key = Uint8List.fromList(store.values['db_key']!);
      store.values
        ..remove('db_key')
        ..['host.key'] = Uint8List(4); // one the core doesn't hold
      core.debugDeliver({
        'type': 'secrets.changed',
        'names': ['db_key', 'host.key'],
      });
      final errors = <Object>[];
      final sub = core.events.listen((_) {}, onError: errors.add);
      for (var i = 0; i < 100 && store.saved.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(store.values['db_key'], key, reason: 'read back from the core');
      expect(store.values.containsKey('host.key'), isFalse, reason: 'none');
      // A name the core refuses, and a store that can't save: errors.
      store.fails = true;
      core.debugDeliver({
        'type': 'secrets.changed',
        'names': ['no such/name!', 'db_key'],
      });
      for (var i = 0; i < 100 && errors.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(errors, [isA<CoreException>(), isA<StateError>()]);
      await sub.cancel();
      // Closed: events after that go nowhere.
      store.fails = false;
      final saving = store.saved.length;
      await core.close();
      core.debugDeliver({
        'type': 'secrets.changed',
        'names': ['db_key'],
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(store.saved.length, saving);
    },
  );

  test('a save that fails after it closed goes nowhere', () async {
    final store = SavingStore();
    final core = await MicnoteCore.open(dataDir: dir.path, secrets: store);
    store.gate = Completer();
    core.debugDeliver({
      'type': 'secrets.changed',
      'names': ['db_key'],
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await core.close();
    store
      ..fails = true
      ..gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });

  test('models elsewhere; a library of another ABI is refused', () async {
    final models = Directory('${dir.path}/elsewhere')..createSync();
    final core = await MicnoteCore.open(
      dataDir: dir.path,
      modelsDir: models.path,
      secrets: MemorySecretStore(),
    );
    final listed = await core.call('models.list@1');
    expect(listed['models_dir'], models.path);
    await core.close();
    await expectLater(
      MicnoteCore.open(
        dataDir: dir.path,
        secrets: MemorySecretStore(),
        abiVersion: () => coreAbiVersion + 1,
      ),
      throwsA(
        isA<StateError>().having((e) => e.message, 'why', contains('ABI')),
      ),
    );
  });

  test('a store that can\'t be opened: why, as a code', () async {
    final file = File('${dir.path}/not-a-folder')..writeAsStringSync('x');
    await expectLater(
      MicnoteCore.open(dataDir: file.path, secrets: MemorySecretStore()),
      throwsA(isA<CoreException>().having((e) => e.code, 'code', 'io')),
    );
    // A secret name the core can't hold.
    final odd = MemorySecretStore()..values['no such/name!'] = Uint8List(1);
    await expectLater(
      MicnoteCore.open(dataDir: dir.path, secrets: odd),
      throwsA(isA<CoreException>().having((e) => e.code, 'code', 'invalid')),
    );
  });

  test('an error reads well', () {
    expect(
      '${CoreException(CoreStatus.io, 'io', 'disk full')}',
      'CoreException(${CoreStatus.io}, io): disk full',
    );
  });

  test('the memory store keeps and forgets', () async {
    final s = MemorySecretStore();
    await s.save('a', Uint8List.fromList([1]));
    expect((await s.loadAll())['a'], [1]);
    await s.save('a', null);
    expect(await s.loadAll(), isEmpty);
  });
}

/// A store that records its saves, and can fail or wait.
class SavingStore extends MemorySecretStore {
  final saved = <String>[];
  bool fails = false;
  Completer<void>? gate;

  @override
  Future<void> save(String name, Uint8List? value) async {
    await gate?.future;
    if (fails) throw StateError("the keychain won't save $name");
    saved.add(name);
    await super.save(name, value);
  }
}
