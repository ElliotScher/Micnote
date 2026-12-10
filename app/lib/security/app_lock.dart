// The optional app lock (stage 7 §4.5; decided 2026-12-10): when it's on,
// Micnote asks to be unlocked when it opens and before a high-risk action
// is confirmed. Where the system has its own prompt (fingerprint, face,
// Windows Hello, the device PIN) that's used; Linux has none, so there the
// lock is a PIN of the app's own.
//
// What it guards against is someone at your computer or phone while it's
// unlocked. It isn't encryption: the data is already encrypted under a key
// in the system keychain, which the lock doesn't change.
//
// - The choice is the core setting `app.lock`: "system", "pin", or none.
// - The PIN is never stored, only a salted PBKDF2-HMAC-SHA256 of it, in the
//   app's secure storage (the keychain). Each wrong PIN from the fifth on
//   makes the next try wait longer (30 s, doubling, up to 15 min).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';
import 'package:micnote_core/micnote_core.dart';

import '../connectors/credentials.dart';

enum LockKind { system, pin }

/// The system's own unlock prompt, where there is one.
abstract interface class SystemAuth {
  Future<bool> available();

  /// True if the user proved it's them; false if they cancelled or failed.
  Future<bool> authenticate(String reason);
}

class LocalAuthSystem implements SystemAuth {
  LocalAuthSystem({LocalAuthentication? auth, bool? linux})
    : _auth = auth ?? LocalAuthentication(),
      _linux = linux ?? Platform.isLinux;

  final LocalAuthentication _auth;
  final bool _linux;

  @override
  Future<bool> available() async {
    if (_linux) return false; // no local_auth on Linux
    try {
      return await _auth.isDeviceSupported();
    } on Exception {
      return false;
    }
  }

  @override
  Future<bool> authenticate(String reason) async {
    try {
      return await _auth.authenticate(localizedReason: reason);
    } on Exception {
      return false; // not enrolled, locked out, cancelled by the system
    }
  }
}

class AppLock {
  AppLock({
    required this.core,
    required this.credentials,
    required this.system,
    DateTime Function()? now,
    this.iterations = 200000,
  }) : _now = now ?? DateTime.now;

  static const setting = 'app.lock';
  static const pinKey = 'app.lock.pin';
  static const minPinLength = 4;

  final CoreClient core;
  final CredentialStore credentials;
  final DateTime Function() _now;
  final SystemAuth system;

  /// PBKDF2's work factor (tests use fewer).
  final int iterations;

  int _wrong = 0;
  DateTime? _waitUntil;
  LockKind? _kind;

  /// The lock that's on, as last read or set: so the screens can ask for
  /// it without waiting.
  LockKind? get current => _kind;

  /// Reads which lock is on.
  Future<LockKind?> kind() async {
    final got = await core.call('settings.get@1', {'key': setting});
    return _kind = switch (got['value']) {
      'system' => LockKind.system,
      'pin' => LockKind.pin,
      _ => null,
    };
  }

  /// Turns the lock on with the system's prompt, once it has worked.
  Future<bool> enableSystem(String reason) async {
    if (!await system.authenticate(reason)) return false;
    await core.call('settings.set@1', {'key': setting, 'value': 'system'});
    _kind = LockKind.system;
    return true;
  }

  /// Turns the lock on with an app PIN (digits only, at least four).
  Future<void> enablePin(String pin) async {
    if (!validPin(pin)) throw ArgumentError.value(pin, 'pin', 'too short');
    final salt = _salt();
    final hash = await _derive(pin, salt, iterations);
    await credentials.write(
      pinKey,
      'pbkdf2-sha256\$$iterations\$${base64.encode(salt)}\$${base64.encode(hash)}',
    );
    await core.call('settings.set@1', {'key': setting, 'value': 'pin'});
    _kind = LockKind.pin;
  }

  Future<void> disable() async {
    await core.call('settings.set@1', {'key': setting, 'value': null});
    await credentials.delete(pinKey);
    _kind = null;
  }

  static bool validPin(String pin) =>
      pin.length >= minPinLength && RegExp(r'^[0-9]+$').hasMatch(pin);

  /// How long until the next PIN may be tried; zero if now.
  Duration get wait {
    final until = _waitUntil;
    if (until == null) return Duration.zero;
    final left = until.difference(_now());
    return left.isNegative ? Duration.zero : left;
  }

  /// Checks a PIN; false if it's wrong, or if a wait is still running.
  Future<bool> checkPin(String pin) async {
    if (wait > Duration.zero) return false;
    final stored = await credentials.read(pinKey);
    final parts = stored?.split(r'$');
    var ok = false;
    if (parts != null && parts.length == 4 && parts[0] == 'pbkdf2-sha256') {
      final want = base64.decode(parts[3]);
      final got = await _derive(
        pin,
        base64.decode(parts[2]),
        int.parse(parts[1]),
      );
      ok = _same(want, got);
    }
    if (ok) {
      _wrong = 0;
      _waitUntil = null;
    } else if (++_wrong >= 5) {
      final seconds = min(30 << (_wrong - 5), 15 * 60);
      _waitUntil = _now().add(Duration(seconds: seconds));
    }
    return ok;
  }

  static Uint8List _salt() {
    final r = Random.secure();
    return Uint8List.fromList(List.generate(16, (_) => r.nextInt(256)));
  }

  // A third of a second on a desktop at the real work factor: off the UI
  // thread. Small ones (tests) run here.
  static Future<List<int>> _derive(String pin, List<int> salt, int rounds) {
    final password = utf8.encode(pin);
    return rounds >= 10000
        ? Isolate.run(() => pbkdf2(password, salt, rounds))
        : Future.value(pbkdf2(password, salt, rounds));
  }

  /// PBKDF2-HMAC-SHA256 (RFC 8018), one 32-byte block.
  @visibleForTesting
  static List<int> pbkdf2(List<int> password, List<int> salt, int rounds) {
    final hmac = Hmac(sha256, password);
    var u = hmac.convert([...salt, 0, 0, 0, 1]).bytes;
    final out = List<int>.of(u);
    for (var i = 1; i < rounds; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < out.length; j++) {
        out[j] ^= u[j];
      }
    }
    return out;
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
