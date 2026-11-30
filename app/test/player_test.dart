// Playback's own layer: finding libmpv on NixOS, setting media_kit up, and
// the real media_kit player (libmpv must be installed where the tests run:
// CI installs libmpv-dev). The player bar itself is in widget_test.dart.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:micnote/features/inbox/player.dart';

/// [seconds] of 16 kHz mono silence as a WAV file.
Uint8List silence(int seconds) {
  const rate = 16000;
  final samples = rate * seconds;
  final b = ByteData(44 + samples * 2);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  b.setUint32(4, 36 + samples * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  b
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little) // PCM
    ..setUint16(22, 1, Endian.little) // mono
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  b.setUint32(40, samples * 2, Endian.little);
  return b.buffer.asUint8List();
}

void main() {
  group('libmpv on NixOS', () {
    String? find(
      Set<String> present, {
      bool isLinux = true,
      Map<String, String> env = const {'USER': 'me', 'HOME': '/home/me'},
    }) => nixLibmpv(isLinux: isLinux, env: env, exists: present.contains);

    test("the user's profile first, then their own, then the system's", () {
      const user = '/etc/profiles/per-user/me/lib/libmpv.so';
      const home = '/home/me/.nix-profile/lib/libmpv.so';
      const system = '/run/current-system/sw/lib/libmpv.so';
      expect(find({user, home, system}), user);
      expect(find({home, system}), home);
      expect(find({system}), system);
      expect(find({}), isNull, reason: 'found by name, as elsewhere');
      expect(find({system}, env: const {}), system, reason: 'no USER, HOME');
    });

    test('not looked for off Linux, or when the path is given', () {
      const all = {'/run/current-system/sw/lib/libmpv.so'};
      expect(find(all, isLinux: false), isNull);
      expect(find(all, env: const {'LIBMPV_LIBRARY_PATH': '/x.so'}), isNull);
    });
  });

  group('setting up', () {
    tearDown(() => playbackProblem = null);

    test('with libmpv: nothing to say', () {
      String? given = 'unset';
      initPlayback(init: (lib) => given = lib);
      expect(given, isNot('unset'));
      expect(playbackProblem, isNull);
    });

    test('without it: the reason, never a crash', () {
      initPlayback(init: (_) => throw StateError('no libmpv.so.2'));
      expect(playbackProblem, contains('libmpv'));
      expect(playbackProblem, contains('no libmpv.so.2'));
    });

    test('media_kit itself (libmpv is installed where tests run)', () {
      initPlayback();
      expect(playbackProblem, isNull);
    });
  });

  test('the app makes media_kit players', () async {
    initPlayback();
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final out = c.read(audioOutProvider)();
    expect(out, isA<MediaKitAudioOut>());
    await out.dispose();
  });

  test('the media_kit player plays, seeks, pauses and closes', () async {
    initPlayback();
    final dir = Directory.systemTemp.createTempSync('micnote_mk');
    addTearDown(() => dir.deleteSync(recursive: true));
    final wav = File('${dir.path}/two.wav')..writeAsBytesSync(silence(2));
    // mpv's null audio output: CI runners have no sound card, and with none
    // mpv never starts playing.
    final player = mk.Player();
    await (player.platform! as mk.NativePlayer).setProperty('ao', 'null');
    final out = MediaKitAudioOut(player);
    final playing = <bool>[];
    final positions = <Duration>[];
    final subs = [
      out.playing.listen(playing.add),
      out.position.listen(positions.add),
    ];
    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 100 && !ok(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    await out.open(wav.path);
    await out.play();
    await until(() => playing.contains(true));
    await out.seek(const Duration(seconds: 1));
    await until(() => positions.any((p) => p >= const Duration(seconds: 1)));
    await out.pause();
    await until(() => playing.last == false);
    for (final s in subs) {
      await s.cancel();
    }
    await out.dispose();
  });
}
