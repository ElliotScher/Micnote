// The core's secrets in the platform's secure storage (stage 4 §4.1):
// the Keychain on Apple systems, the Keystore on Android, the Secret
// Service (libsecret) on Linux, DPAPI on Windows.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:micnote_core/micnote_core.dart';

class SecureSecretStore implements SecretStore {
  SecureSecretStore([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  // The app's own entries, apart from anything else the storage holds.
  static const _prefix = 'micnote.core/';

  @override
  Future<Map<String, Uint8List>> loadAll() async {
    final all = await _storage.readAll();
    return {
      for (final MapEntry(:key, :value) in all.entries)
        if (key.startsWith(_prefix))
          key.substring(_prefix.length): base64Decode(value),
    };
  }

  @override
  Future<void> save(String name, Uint8List? value) => value == null
      ? _storage.delete(key: '$_prefix$name')
      : _storage.write(key: '$_prefix$name', value: base64Encode(value));
}
