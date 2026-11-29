// The app's screens against a fake core: first run, the inbox's panes,
// a core that won't open, and settings.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/app.dart';
import 'package:micnote/features/devices/pair_dialog.dart';
import 'package:micnote/features/inbox/player.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

class FakeCore implements CoreClient {
  FakeCore({this.onboarded = false});

  bool onboarded;
  final calls = <String>[];
  List<Map<String, Object?>> devices = [];
  final searches = <String>[];
  // The decrypted audio recordings.audio@1 hands back; refused when null.
  String? audioPath;
  // What submit does: return a job id, or throw.
  Future<int> Function(String method, Map<String, Object?> params) onSubmit = (
    _,
    _,
  ) async => 7;

  void emit(Map<String, Object?> event) => _events.add(event);
  final _events = StreamController<Map<String, Object?>>.broadcast();

  static const recording = {
    'id': 1,
    'start_unix_ms': 1764000000000,
    'duration_ms': 65000,
    'state': 'planned',
  };

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    calls.add(method);
    switch (method) {
      case 'settings.get@1':
        return {'key': params['key'], 'value': onboarded};
      case 'settings.set@1':
        onboarded = params['value'] == true;
        return {};
      case 'recordings.audio@1':
        if (audioPath == null) {
          throw CoreException(CoreStatus.crypto, 'no_host_key', 'no host key');
        }
        return {'path': audioPath, 'duration_ms': 65000};
      case 'search.query@1':
        searches.add(params['q'] as String);
        return {
          'hits': (params['q'] as String).contains('budg')
              ? [
                  {
                    'recording': 1,
                    'start_ms': 64000,
                    'end_ms': 66000,
                    'text': 'Email Jeff about the budget.',
                  },
                ]
              : <Object?>[],
        };
      case 'devices.list@1':
        return {'devices': devices};
      case 'recordings.list@1':
        return {
          'recordings': onboarded ? [recording] : <Object?>[],
        };
      case 'transcripts.get@1':
        return {
          'segments': [
            {
              'start_ms': 0,
              'end_ms': 4000,
              'text': 'Email Jeff about the budget.',
            },
          ],
        };
      case 'actions.list@1':
        return {
          'actions': [
            {
              'connector': 'email',
              'type': 'send_email',
              'draft': {
                'params': {
                  'to': ['jeff@example.com'],
                  'subject': 'Budget',
                },
                'missing_fields': ['body_markdown'],
              },
            },
          ],
        };
      case 'models.list@1':
        return {
          'device': {'class': 'desktop', 'ram_mb': 16384, 'gpu': true},
          'models_dir': '/models',
          'chosen': {'asr': 'whisper', 'vad': null, 'llm': 'qwen'},
          'models': [
            {
              'id': 'whisper',
              'bytes': 574000000,
              'license': 'MIT',
              'state': 'present',
              'url': 'https://example.org/w.bin',
            },
            {
              'id': 'qwen',
              'bytes': 3032000000,
              'license': 'Apache-2.0',
              'state': 'missing',
              'url': 'https://example.org/q.gguf',
            },
          ],
        };
    }
    throw CoreException(CoreStatus.invalid, 'unknown_method', method);
  }

  @override
  Future<int> submit(String method, [Map<String, Object?> params = const {}]) {
    calls.add(method);
    return onSubmit(method, params);
  }

  @override
  bool cancel(int job) => false;

  @override
  Future<void> close() => _events.close();
}

class FakeAudioOut implements AudioOut {
  String? opened;
  final seeks = <Duration>[];
  bool disposed = false;
  final _position = StreamController<Duration>.broadcast();
  final _playing = StreamController<bool>.broadcast();

  void at(Duration d) => _position.add(d);

  @override
  Future<void> open(String path) async => opened = path;
  @override
  Future<void> play() async => _playing.add(true);
  @override
  Future<void> pause() async => _playing.add(false);
  @override
  Future<void> seek(Duration to) async => seeks.add(to);
  @override
  Stream<Duration> get position => _position.stream;
  @override
  Stream<bool> get playing => _playing.stream;
  @override
  Future<void> dispose() async => disposed = true;
}

Widget app(FakeCore core, {FakeAudioOut? audio}) => ProviderScope(
  overrides: [
    coreProvider.overrideWith((ref) async => core),
    audioOutProvider.overrideWithValue(() => audio ?? FakeAudioOut()),
  ],
  child: const MicnoteApp(),
);

void main() {
  setUp(() {
    final view =
        TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
    view.physicalSize = const Size(1400, 900);
    view.devicePixelRatio = 1;
  });

  testWidgets('first run: the three steps, then the empty inbox', (
    tester,
  ) async {
    final core = FakeCore();
    await tester.pumpWidget(app(core));
    await tester.pumpAndSettle();
    expect(find.text('Welcome'), findsOneWidget);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('Your privacy'), findsOneWidget);
    expect(
      find.textContaining('Everything happens on this device'),
      findsOneWidget,
    );
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('AI models'), findsOneWidget);
    expect(find.textContaining('downloaded'), findsWidgets);
    expect(find.textContaining('None suits this device'), findsOneWidget);
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Your privacy'), findsOneWidget);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    core.onboarded = false; // what Get started must change
    await tester.tap(find.text('Get started'));
    await tester.pumpAndSettle();
    expect(core.onboarded, isTrue);
    expect(find.text('Micnote'), findsOneWidget);
    expect(
      find.text('Pick a recording to read what was said.'),
      findsOneWidget,
    );
  });

  testWidgets('the inbox: a recording, what was said, its draft', (
    tester,
  ) async {
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    expect(find.textContaining('1:05'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    expect(find.text('Email Jeff about the budget.'), findsOneWidget);
    expect(find.text('email.send_email'), findsOneWidget);
    expect(find.text('Still needed: body_markdown'), findsOneWidget);
  });

  testWidgets('playing a recording, then its decrypted copy is deleted', (
    tester,
  ) async {
    final dir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('micnote_play'),
    );
    final file = File('${dir!.path}/1.opus')..writeAsStringSync('OggS');
    final core = FakeCore(onboarded: true)..audioPath = file.path;
    final audio = FakeAudioOut();
    await tester.pumpWidget(app(core, audio: audio));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Play'));
    await tester.pumpAndSettle();
    expect(audio.opened, file.path);
    expect(find.byTooltip('Pause'), findsOneWidget);
    audio.at(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.text('0:30 / 1:05'), findsOneWidget);
    await tester.tap(find.byType(Slider)); // the middle: about 0:32
    await tester.pumpAndSettle();
    expect(audio.seeks, isNotEmpty);
    await tester.tap(find.byTooltip('Pause'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Play'), findsOneWidget);
    // Gone from the screen: the player closes and the copy is deleted.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      for (var i = 0; i < 50 && file.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(audio.disposed, isTrue);
    expect(file.existsSync(), isFalse);
    await tester.runAsync(() => dir.delete(recursive: true));
  });

  testWidgets('a recording that can\'t be decrypted says so', (tester) async {
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Play'));
    await tester.pumpAndSettle();
    expect(find.text("Can't play it: no host key"), findsOneWidget);
  });

  testWidgets('a narrow window shows one pane at a time', (tester) async {
    TestWidgetsFlutterBinding
        .instance
        .platformDispatcher
        .views
        .first
        .physicalSize = const Size(
      500,
      900,
    );
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.graphic_eq), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.graphic_eq), findsOneWidget);
  });

  testWidgets('a core that can\'t open is explained, with a retry', (
    tester,
  ) async {
    var attempts = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          coreProvider.overrideWith((ref) async {
            attempts++;
            throw CoreException(
              CoreStatus.crypto,
              'crypto',
              'mn_context_create failed',
            );
          }),
        ],
        child: const MicnoteApp(),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text("Micnote couldn't start"), findsOneWidget);
    expect(find.textContaining('stored encrypted'), findsOneWidget);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
  });

  testWidgets('settings: models, privacy and the core\'s version', (
    tester,
  ) async {
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.settings_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.textContaining('switched off'), findsOneWidget);
    expect(find.textContaining('libmicnote'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Micnote'), findsOneWidget);
  });

  group('pairing', () {
    Future<FakeCore> open(WidgetTester tester) async {
      final core = FakeCore(onboarded: true);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [coreProvider.overrideWith((ref) async => core)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showPairDialog(
                  context,
                  ports: const ['/dev/ttyACM0', '/dev/ttyACM1'],
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return core;
    }

    testWidgets('shows the colours, then paired', (tester) async {
      final core = await open(tester);
      expect(find.text('Pair a puck'), findsOneWidget);
      expect(
        find.textContaining('Hold its button for 5 seconds'),
        findsOneWidget,
      );
      await tester.tap(find.text('Pair'));
      await tester.pump(); // a spinner turns while it waits: never "settled"
      await tester.pump();
      expect(core.calls, contains('devices.pair@1'));
      core.emit({'type': 'job.progress', 'job': 99}); // someone else's
      core.emit({
        'type': 'pairing.sas',
        'job': 7,
        'colours': ['red', 'cyan', 'blue', 'mauve'],
      });
      await tester.pumpAndSettle();
      expect(find.text("Press the puck's button"), findsOneWidget);
      expect(find.text('red'), findsOneWidget);
      expect(find.text('mauve'), findsOneWidget, reason: 'unknown: grey');
      core.emit({'type': 'job.done', 'job': 7});
      await tester.pumpAndSettle();
      expect(find.text('Paired'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('Paired'), findsNothing);
    });

    testWidgets('a failure is explained, and can be retried', (tester) async {
      final core = await open(tester);
      await tester.tap(find.text('Pair'));
      await tester.pump(); // a spinner turns while it waits: never "settled"
      await tester.pump();
      core.emit({
        'type': 'job.failed',
        'job': 7,
        'error': "the puck isn't in pairing mode",
      });
      await tester.pumpAndSettle();
      expect(find.text('Not paired'), findsOneWidget);
      expect(find.text("the puck isn't in pairing mode"), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('Pair a puck'), findsOneWidget);
      core.onSubmit = (_, _) async =>
          throw CoreException(CoreStatus.invalid, 'invalid_params', 'bad port');
      await tester.tap(find.text('Pair'));
      await tester.pump();
      await tester.pumpAndSettle(); // refused at once: no spinner left
      expect(find.text('bad port'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Not paired'), findsNothing);
    });

    testWidgets('with no port found, one is typed', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => FakeCore(onboarded: true)),
          ],
          child: const MaterialApp(home: PairDialog(ports: [])),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('type its port'), findsOneWidget);
      await tester.tap(find.text('Pair')); // nothing typed: nothing happens
      await tester.pumpAndSettle();
      expect(find.text('Pair a puck'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'COM3');
      await tester.tap(find.text('Pair'));
      await tester.pump();
      expect(find.text('Pairing…'), findsOneWidget);
    });
  });

  testWidgets('the pucks screen lists what is paired', (tester) async {
    final core = FakeCore(onboarded: true)
      ..devices = [
        {
          'name': 'Puck 0708',
          'device_id': '0102030405060708',
          'fw_version': '0.1.0',
          'last_seen': 1764000000000,
        },
        {
          'name': 'Spare',
          'device_id': 'aa',
          'fw_version': '',
          'last_seen': null,
        },
      ];
    await tester.pumpWidget(app(core));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Pucks'));
    await tester.pumpAndSettle();
    expect(find.text('Puck 0708'), findsOneWidget);
    expect(find.textContaining('firmware 0.1.0'), findsOneWidget);
    expect(find.textContaining('Not synced yet'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Micnote'), findsOneWidget);
  });

  test('typed words become a query that cannot be a syntax error', () {
    expect(ftsQuery(''), isNull);
    expect(ftsQuery('   '), isNull);
    expect(ftsQuery('"'), isNull);
    expect(ftsQuery('budg'), '"budg"*');
    expect(ftsQuery(' pull  req '), '"pull" "req"*');
    expect(ftsQuery('don\'t NOT "x'), '"don\'t" "NOT" "x"*');
  });

  testWidgets('searching what was said, and opening a hit', (tester) async {
    final core = FakeCore(onboarded: true);
    await tester.pumpWidget(app(core));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), 'budg');
    await tester.pumpAndSettle();
    expect(core.searches.last, '"budg"*');
    expect(find.text('Recording 1, at 1:04'), findsOneWidget);
    await tester.tap(find.text('Recording 1, at 1:04'));
    await tester.pumpAndSettle();
    expect(find.text('Email Jeff about the budget.'), findsWidgets);
    await tester.enterText(find.byType(SearchBar), 'zebra');
    await tester.pumpAndSettle();
    expect(find.text('Nothing found.'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.textContaining('planned'), findsOneWidget);
    expect(find.text('zebra'), findsNothing, reason: 'the box is emptied too');
  });
}
