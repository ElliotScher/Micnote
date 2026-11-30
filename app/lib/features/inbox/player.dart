// Playing a recording (stage 4 PR 2; §8 decided a temporary file). The core
// decrypts the recording into a .opus file in its own folder
// (recordings.audio@1); this plays it, and deletes it when the bar goes
// away. Playback is media_kit (libmpv), which plays Ogg Opus on every
// desktop; just_audio, the plan's first idea, has no Linux backend.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:micnote_core/micnote_core.dart';

import '../../state/providers.dart';

/// Why playback can't work on this computer; null when it can.
String? playbackProblem;

/// Sets up media_kit, once, before the app starts. Never throws: without
/// libmpv the app still runs, and the player bar says why it can't play.
/// [init] stands in for media_kit's own set-up in tests.
void initPlayback({void Function(String? libmpv)? init}) {
  try {
    (init ?? _initMediaKit)(
      nixLibmpv(
        isLinux: Platform.isLinux,
        env: Platform.environment,
        exists: (path) => File(path).existsSync(),
      ),
    );
  } on Object catch (e) {
    playbackProblem =
        'playing needs libmpv (on Debian or Ubuntu: apt install libmpv2), '
        'and it wasn\'t found ($e)';
  }
}

void _initMediaKit(String? libmpv) =>
    mk.MediaKit.ensureInitialized(libmpv: libmpv);

/// On NixOS, libmpv installed for the user or the system is in a profile's
/// lib folder, which the dynamic loader doesn't search by name. Null when
/// none is there (other Linux distributions find it by name), when
/// LIBMPV_LIBRARY_PATH says where it is, or off Linux.
@visibleForTesting
String? nixLibmpv({
  required bool isLinux,
  required Map<String, String> env,
  required bool Function(String path) exists,
}) {
  if (!isLinux || env['LIBMPV_LIBRARY_PATH'] != null) return null;
  final candidates = [
    if (env['USER'] case final user?) '/etc/profiles/per-user/$user/lib',
    if (env['HOME'] case final home?) '$home/.nix-profile/lib',
    '/run/current-system/sw/lib',
  ];
  for (final dir in candidates) {
    final lib = '$dir/libmpv.so';
    if (exists(lib)) return lib;
  }
  return null;
}

/// What the bar needs from a player; a fake in tests.
abstract interface class AudioOut {
  Future<void> open(String path);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration to);
  Stream<Duration> get position;
  Stream<bool> get playing;
  Future<void> dispose();
}

class MediaKitAudioOut implements AudioOut {
  /// A new media_kit player, or [player] (tests give one with no audio
  /// device to need).
  MediaKitAudioOut([mk.Player? player]) : _player = player ?? mk.Player();

  final mk.Player _player;

  @override
  Future<void> open(String path) => _player.open(mk.Media(path), play: false);
  @override
  Future<void> play() => _player.play();
  @override
  Future<void> pause() => _player.pause();
  @override
  Future<void> seek(Duration to) => _player.seek(to);
  @override
  Stream<Duration> get position => _player.stream.position;
  @override
  Stream<bool> get playing => _player.stream.playing;
  @override
  Future<void> dispose() => _player.dispose();
}

/// Makes a player for each bar.
final audioOutProvider = Provider<AudioOut Function()>(
  (ref) => MediaKitAudioOut.new,
);

enum _State { idle, loading, ready, failed }

/// Play / pause and a position slider for one recording.
class PlayerBar extends ConsumerStatefulWidget {
  const PlayerBar({super.key, required this.recording});

  final int recording;

  @override
  ConsumerState<PlayerBar> createState() => _PlayerBarState();
}

class _PlayerBarState extends ConsumerState<PlayerBar> {
  AudioOut? _out;
  String? _file;
  _State _state = _State.idle;
  String _error = '';
  Duration _length = Duration.zero;
  Duration _at = Duration.zero;
  bool _playing = false;
  final _subs = <StreamSubscription<Object?>>[];

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    final out = _out;
    final file = _file;
    unawaited(() async {
      await out?.dispose();
      // The decrypted copy goes as soon as it isn't playing.
      if (file != null) {
        try {
          await File(file).delete();
        } on FileSystemException {
          // Already gone; the core empties the folder at start anyway.
        }
      }
    }());
    super.dispose();
  }

  Future<void> _start() async {
    if (playbackProblem case final why?) {
      setState(() {
        _error = why;
        _state = _State.failed;
      });
      return;
    }
    setState(() => _state = _State.loading);
    // A previous attempt's player, if it failed part way.
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    unawaited(_out?.dispose());
    _out = null;
    try {
      final core = await ref.read(coreProvider.future);
      final got = await core.call('recordings.audio@1', {
        'recording': widget.recording,
      });
      if (!mounted) return;
      _file = got['path'] as String;
      _length = Duration(milliseconds: got['duration_ms'] as int);
      final out = ref.read(audioOutProvider)();
      _out = out;
      _subs
        ..add(
          out.position.listen((p) {
            if (mounted) setState(() => _at = p);
          }),
        )
        ..add(
          out.playing.listen((p) {
            if (mounted) setState(() => _playing = p);
          }),
        );
      await out.open(_file!);
      await out.play();
      if (mounted) setState(() => _state = _State.ready);
    } on CoreException catch (e) {
      _fail(e.message);
    } on Object catch (e) {
      // The player itself: a file it can't open, an audio device it can't
      // use. Shown, rather than a bar that spins for ever.
      _fail('$e');
    }
  }

  void _fail(String why) {
    if (!mounted) return;
    setState(() {
      _error = why;
      _state = _State.failed;
    });
  }

  static String _clock(Duration d) {
    final s = d.inSeconds;
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final at = _at > _length ? _length : _at;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Row(
        children: [
          switch (_state) {
            _State.idle || _State.failed => IconButton(
              tooltip: 'Play',
              icon: const Icon(Icons.play_arrow),
              onPressed: _start,
            ),
            _State.loading => const Padding(
              padding: EdgeInsets.all(12),
              child: SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
            _State.ready => IconButton(
              tooltip: _playing ? 'Pause' : 'Play',
              icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
              onPressed: () => _playing ? _out!.pause() : _out!.play(),
            ),
          },
          Expanded(
            child: _state == _State.failed
                ? Text(
                    "Can't play it: $_error",
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  )
                : Slider(
                    value: at.inMilliseconds.toDouble(),
                    max: _length.inMilliseconds.clamp(1, 1 << 31).toDouble(),
                    onChanged: _state == _State.ready
                        ? (v) => _out!.seek(Duration(milliseconds: v.round()))
                        : null,
                  ),
          ),
          if (_state != _State.failed)
            Text(
              '${_clock(at)} / ${_clock(_length)}',
              style: Theme.of(context).textTheme.labelSmall,
            ),
        ],
      ),
    );
  }
}
