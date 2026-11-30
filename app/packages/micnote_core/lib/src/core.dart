// MicnoteCore: libmicnote for Dart (stage 4 §4.1).
//
// - Calls run mn_call on a background isolate (Isolate.run), so the UI
//   isolate never blocks on the store or a model.
// - Events arrive on core threads; a NativeCallable.listener (callable from
//   any thread) takes each one, as a copy the core hands over
//   (MN_EVENTS_OWNED), and puts it on a stream.
// - Secrets come from a SecretStore (the platform's secure storage in the
//   app): all of them go to the core when it opens, and when the core
//   reports a change (secrets.changed), the new value is read back and
//   saved. The database key is made here, and saved, before the first open,
//   so the database can never be left with a key nobody stored.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'bindings.dart' as b;

/// The C ABI version this wrapper speaks (micnote.h's MN_ABI_VERSION).
const int coreAbiVersion = b.MN_ABI_VERSION;

/// Status codes (micnote.h).
abstract final class CoreStatus {
  static const ok = b.MN_OK;
  static const invalid = b.MN_E_INVALID;
  static const io = b.MN_E_IO;
  static const crypto = b.MN_E_CRYPTO;
  static const notFound = b.MN_E_NOT_FOUND;
  static const model = b.MN_E_MODEL;
}

/// An error the core returned: its status, a stable code for programs
/// ("not_found", "invalid_params", ...) and a message for people.
class CoreException implements Exception {
  CoreException(this.status, this.code, this.message);

  final int status;
  final String code;
  final String message;

  @override
  String toString() => 'CoreException($status, $code): $message';
}

/// Where the core's secrets live between runs.
abstract interface class SecretStore {
  /// Every secret stored for the core, by name.
  Future<Map<String, Uint8List>> loadAll();

  /// Stores `value` under `name`, or removes it when `value` is null.
  Future<void> save(String name, Uint8List? value);
}

/// A secret store in memory: for tests, and nothing else.
class MemorySecretStore implements SecretStore {
  final Map<String, Uint8List> values = {};

  @override
  Future<Map<String, Uint8List>> loadAll() async => Map.of(values);

  @override
  Future<void> save(String name, Uint8List? value) async {
    if (value == null) {
      values.remove(name);
    } else {
      values[name] = value;
    }
  }
}

/// What the app uses of the core: [MicnoteCore], or a fake in widget tests.
abstract interface class CoreClient {
  /// What the core reports: job.progress, recording.new, items.ready, ...
  Stream<Map<String, Object?>> get events;

  /// Calls `method` ("recordings.list@1") with `params`; throws
  /// [CoreException] on an error.
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]);

  /// Queues a job and returns its id.
  Future<int> submit(String method, [Map<String, Object?> params = const {}]);

  /// Cancels a queued or running job; false if it's neither.
  bool cancel(int job);

  Future<void> close();
}

typedef _EventFn = Void Function(Pointer<Void>, Pointer<Char>);

class MicnoteCore implements CoreClient {
  MicnoteCore._(this._ctx, this._listener, this._events, this._secrets);

  final Pointer<b.mn_context> _ctx;
  final NativeCallable<_EventFn> _listener;
  final StreamController<Map<String, Object?>> _events;
  final SecretStore _secrets;
  bool _closed = false;

  /// Opens the store in `dataDir` (models in `modelsDir`, or dataDir/models).
  /// [abiVersion] stands in for the library's own in tests.
  static Future<MicnoteCore> open({
    required String dataDir,
    String? modelsDir,
    required SecretStore secrets,
    int Function()? abiVersion,
  }) async {
    final abi = (abiVersion ?? b.mn_abi_version)();
    if (abi != coreAbiVersion) {
      throw StateError(
        'libmicnote speaks ABI $abi; this wrapper, $coreAbiVersion',
      );
    }
    final held = await secrets.loadAll();
    if (!held.containsKey('db_key')) {
      final key = newDbKey();
      await secrets.save('db_key', key);
      held['db_key'] = key;
    }

    final events = StreamController<Map<String, Object?>>.broadcast();
    late final MicnoteCore core;
    final listener = NativeCallable<_EventFn>.listener((
      Pointer<Void> _,
      Pointer<Char> json,
    ) {
      final text = json.cast<Utf8>().toDartString();
      b.mn_free(json.cast());
      core._onEvent(jsonDecode(text) as Map<String, Object?>);
    });

    final ctx = using((arena) {
      final list = arena<b.mn_secret>(held.length);
      var i = 0;
      for (final MapEntry(:key, :value) in held.entries) {
        final data = arena<Uint8>(value.length);
        data.asTypedList(value.length).setAll(0, value);
        list[i]
          ..name = key.toNativeUtf8(allocator: arena).cast()
          ..data = data
          ..len = value.length;
        i++;
      }
      final config = b.mn_config.$allocate(
        arena,
        data_dir: dataDir.toNativeUtf8(allocator: arena).cast(),
        models_dir: modelsDir == null
            ? nullptr
            : modelsDir.toNativeUtf8(allocator: arena).cast(),
        secrets: list,
        secret_count: held.length,
        on_event: listener.nativeFunction,
        user_data: nullptr,
        flags: b.MN_EVENTS_OWNED,
      );
      final out = arena<Pointer<b.mn_context>>();
      final status = b.mn_context_create(config, out);
      // The core copied what it needs; wipe the copies made here.
      for (var k = 0; k < held.length; k++) {
        list[k].data.asTypedList(list[k].len).fillRange(0, list[k].len, 0);
      }
      if (status != CoreStatus.ok) {
        listener.close();
        unawaited(events.close());
        throw CoreException(
          status,
          _openCode(status),
          'mn_context_create failed',
        );
      }
      return out.value;
    });
    core = MicnoteCore._(ctx, listener, events, secrets);
    return core;
  }

  /// 32 random bytes for a new database key.
  static Uint8List newDbKey() {
    final random = Random.secure();
    return Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
  }

  /// What the core reports: job.progress, recording.new, items.ready, ...
  /// A failure to save a secret the core changed arrives as an error.
  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  /// Calls `method` ("recordings.list@1") with `params`.
  @override
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    _checkOpen();
    final address = _ctx.address;
    final body = jsonEncode(params);
    final (status, json) = await Isolate.run(
      () => _callNow(address, method, body),
    );
    final result = jsonDecode(json) as Map<String, Object?>;
    if (status != CoreStatus.ok) {
      throw _error(status, result);
    }
    return result;
  }

  /// Queues a job ("sync.run@1", ...) and returns its id; its progress and
  /// outcome arrive as events.
  @override
  Future<int> submit(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    _checkOpen();
    final address = _ctx.address;
    final body = jsonEncode(params);
    final (status, job, error) = await Isolate.run(
      () => _submitNow(address, method, body),
    );
    if (status != CoreStatus.ok) {
      throw _error(status, jsonDecode(error) as Map<String, Object?>);
    }
    return job;
  }

  /// Cancels a queued or running job; false if it's neither.
  @override
  bool cancel(int job) {
    _checkOpen();
    return b.mn_cancel(_ctx, job) == CoreStatus.ok;
  }

  /// Closes the store (waiting for running jobs to stop).
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final address = _ctx.address;
    await Isolate.run(
      () => b.mn_context_destroy(Pointer<b.mn_context>.fromAddress(address)),
    );
    _listener.close();
    await _events.close();
  }

  void _checkOpen() {
    if (_closed) throw StateError('MicnoteCore is closed');
  }

  /// Delivers [event] as if the core had sent it. For tests: the core only
  /// changes a secret while pairing with a puck.
  void debugDeliver(Map<String, Object?> event) => _onEvent(event);

  void _onEvent(Map<String, Object?> event) {
    if (_events.isClosed) return;
    if (event['type'] == 'secrets.changed') {
      unawaited(_saveSecrets(event['names'] as List<Object?>));
    }
    _events.add(event);
  }

  Future<void> _saveSecrets(List<Object?> names) async {
    for (final name in names.cast<String>()) {
      try {
        final got = await call('secrets.get@1', {'name': name});
        final value = got['value'] as String?;
        await _secrets.save(name, value == null ? null : base64Decode(value));
      } catch (e, stack) {
        if (!_events.isClosed) _events.addError(e, stack);
      }
    }
  }

  static CoreException _error(int status, Map<String, Object?> body) {
    final error = body['error'] as Map<String, Object?>? ?? const {};
    return CoreException(
      status,
      error['code'] as String? ?? 'unknown',
      error['message'] as String? ?? 'the core gave no message',
    );
  }

  static String _openCode(int status) => switch (status) {
    CoreStatus.crypto => 'crypto',
    CoreStatus.io => 'io',
    CoreStatus.invalid => 'invalid',
    // Only when the C++ throws, which can't happen (core/src/api/abi.cpp).
    _ => 'internal', // coverage:ignore-line
  };
}

// These run on a background isolate: plain values in and out.
(int, String) _callNow(int address, String method, String params) =>
    using((arena) {
      final out = arena<Pointer<Char>>();
      final status = b.mn_call(
        Pointer<b.mn_context>.fromAddress(address),
        method.toNativeUtf8(allocator: arena).cast(),
        params.toNativeUtf8(allocator: arena).cast(),
        out,
      );
      final json = out.value == nullptr
          ? '{}'
          : out.value.cast<Utf8>().toDartString();
      b.mn_free(out.value.cast());
      return (status, json);
    });

(int, int, String) _submitNow(int address, String method, String params) =>
    using((arena) {
      final job = arena<Uint64>();
      final error = arena<Pointer<Char>>();
      final status = b.mn_submit(
        Pointer<b.mn_context>.fromAddress(address),
        method.toNativeUtf8(allocator: arena).cast(),
        params.toNativeUtf8(allocator: arena).cast(),
        job,
        error,
      );
      final text = error.value == nullptr
          ? '{}'
          : error.value.cast<Utf8>().toDartString();
      b.mn_free(error.value.cast());
      return (status, job.value, text);
    });
