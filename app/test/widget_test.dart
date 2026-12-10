// The app's screens against a fake core: first run, the inbox's panes,
// a core that won't open, and settings.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:micnote/app.dart';
import 'package:micnote/features/devices/devices_page.dart';
import 'package:micnote/features/devices/pair_dialog.dart';
import 'package:micnote/features/devices/usb_ports.dart';
import 'package:micnote/features/inbox/player.dart';
import 'package:micnote/features/settings/model_download.dart';
import 'package:micnote/features/settings/model_downloads.dart';
import 'package:micnote/features/settings/models_section.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

import 'a11y.dart';

class FakeCore implements CoreClient {
  FakeCore({bool onboarded = false}) {
    this.onboarded = onboarded;
  }

  /// The core's settings (settings.get@1 / set@1).
  final settings = <String, Object?>{};
  bool get onboarded => settings['app.onboarded'] == true;
  set onboarded(bool v) => settings['app.onboarded'] = v;
  final calls = <String>[];
  List<Map<String, Object?>> devices = [];
  final searches = <String>[];
  List<String> lookups = [];
  final fetchResults = <Map<String, Object?>>[];
  final moves = <String>[];
  // What actions.move@1 answers.
  Future<Map<String, Object?>> Function(Map<String, Object?> params) onMove = (
    _,
  ) async => throw CoreException(CoreStatus.invalid, 'not_allowed', 'no');
  // The decrypted audio recordings.audio@1 hands back; refused when null.
  String? audioPath;
  // What submit does: return a job id, or throw.
  Future<int> Function(String method, Map<String, Object?> params) onSubmit = (
    _,
    _,
  ) async => 7;

  // Calls that fail (a CoreException, or anything thrown) when set.
  Object? transcriptFails;
  Object? recordingsFail;
  Object? searchFails;
  Object? devicesFail;
  // recordings.audio@1 waits for this when set.
  Completer<void>? audioGate;
  // What each submit was given.
  final submitted = <Map<String, Object?>>[];

  // actions.list@1: how often, refused, and more than the two below.
  int listed = 0;
  bool actionsFail = false;
  List<Map<String, Object?>> extraActions = [];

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
        return {'key': params['key'], 'value': settings[params['key']]};
      case 'settings.set@1':
        settings[params['key'] as String] = params['value'];
        return {};
      case 'recordings.audio@1':
        await audioGate?.future;
        if (audioPath == null) {
          throw CoreException(CoreStatus.crypto, 'no_host_key', 'no host key');
        }
        return {'path': audioPath, 'duration_ms': 65000};
      case 'search.query@1':
        if (searchFails case final e?) throw e;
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
        if (devicesFail case final e?) throw e;
        return {'devices': devices};
      case 'recordings.list@1':
        if (recordingsFail case final e?) throw e;
        return {
          'recordings': onboarded ? [recording] : <Object?>[],
        };
      case 'transcripts.get@1':
        if (transcriptFails case final e?) throw e;
        return {
          'segments': [
            {
              'start_ms': 0,
              'end_ms': 4000,
              'text': 'Email Jeff about the budget.',
            },
          ],
        };
      case 'planner.lookups@1':
        lookups = (params['fetchers'] as List<Object?>).cast<String>();
        return {'fetchers': lookups};
      case 'planner.register_connector@1':
        return {'connector': 'x', 'version': 1, 'actions': <Object?>[]};
      case 'planner.fetch_result@1':
        fetchResults.add(params);
        return {};
      case 'actions.move@1':
        moves.add(params['move'] as String);
        return onMove(params);
      case 'actions.list@1':
        listed++;
        if (actionsFail) {
          throw CoreException(CoreStatus.io, 'io', 'the disk is gone');
        }
        return {
          'actions': [
            ...extraActions,
            {
              'id': 3,
              'item': 2,
              'recording': 1,
              'state': 'draft',
              'revision': 1,
              'risk': 'high',
              'last_run': null,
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
            {
              'id': 4,
              'item': 3,
              'recording': 1,
              'state': 'done',
              'revision': 2,
              'risk': 'medium',
              'connector': 'github',
              'type': 'create_issue',
              'draft': {'params': <String, Object?>{}},
              'last_run': {
                'started_at': 1764000000000,
                'finished_at': 1764000001000,
                'outcome': 'done',
                'result': {'url': 'https://github.com/a/b/issues/9'},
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
              'file': 'q.gguf',
              'sha256': 'ab' * 32,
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
    submitted.add(params);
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

  Object? openFails;

  @override
  Future<void> open(String path) async {
    if (openFails case final e?) throw e;
    opened = path;
  }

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

// Not const: compiled together, the whole suite would otherwise build the
// app as a compile-time constant, and its constructor would never count as
// run (coverage).
final _appKey = GlobalKey(debugLabel: 'app');

Widget app(
  FakeCore core, {
  FakeAudioOut? audio,
  List<Override> overrides = const [],
}) => ProviderScope(
  overrides: [
    coreProvider.overrideWith((ref) async => core),
    audioOutProvider.overrideWithValue(() => audio ?? FakeAudioOut()),
    ...overrides,
  ],
  child: MicnoteApp(key: _appKey),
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

  testWidgets('when the player fails, or there is no libmpv, it says why', (
    tester,
  ) async {
    final core = FakeCore(onboarded: true)..audioPath = '/nowhere/1.opus';
    final audio = FakeAudioOut()..openFails = StateError('no audio device');
    await tester.pumpWidget(app(core, audio: audio));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Play'));
    await tester.pumpAndSettle();
    expect(find.textContaining('no audio device'), findsOneWidget);
    // Trying again makes a new player, and without libmpv says so at once.
    playbackProblem = 'playing needs libmpv';
    addTearDown(() => playbackProblem = null);
    await tester.tap(find.byTooltip('Play'));
    await tester.pumpAndSettle();
    expect(find.text("Can't play it: playing needs libmpv"), findsOneWidget);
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
    await tester.scrollUntilVisible(find.textContaining('libmicnote'), 200);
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
      await checkAccessibility(tester);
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
      await checkAccessibility(tester);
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

  testWidgets('the actions page: what waits on you, and what ran', (
    tester,
  ) async {
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.text('email.send_email'), findsOneWidget);
    expect(find.text('github.create_issue'), findsNothing);
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    expect(find.text('github.create_issue'), findsOneWidget);
    expect(find.textContaining('issues/9'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Micnote'), findsOneWidget);
  });

  testWidgets('the actions page: refreshed by events, undone and discarded', (
    tester,
  ) async {
    Map<String, Object?> ran(int id, String state) => {
      'id': id,
      'item': id,
      'recording': 1,
      'state': state,
      'revision': 1,
      'risk': 'low',
      'connector': 'github',
      'type': 'comment',
      'draft': {'params': <String, Object?>{}},
      'last_run': {'outcome': 'done', 'result': <String, Object?>{}},
    };
    final core = FakeCore(onboarded: true)
      ..extraActions = [ran(5, 'undone'), ran(6, 'discarded')];
    await tester.pumpWidget(app(core));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.undo), findsOneWidget);
    expect(find.byIcon(Icons.block), findsOneWidget);
    expect(find.text('Undone'), findsOneWidget, reason: 'no time: none run');
    final before = core.listed;
    for (final type in ['action.changed', 'action.drafted', 'items.ready']) {
      core.emit({'type': type});
      await tester.pumpAndSettle();
    }
    expect(core.listed, before + 3);
    core.emit({'type': 'job.progress'}); // not about actions
    await tester.pumpAndSettle();
    expect(core.listed, before + 3);
  });

  testWidgets('the actions page says when they can\'t be listed', (
    tester,
  ) async {
    await tester.pumpWidget(app(FakeCore(onboarded: true)..actionsFail = true));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't list them"), findsOneWidget);
    expect(find.textContaining('the disk is gone'), findsOneWidget);
  });

  group('the pucks screen', () {
    Future<FakeCore> open(WidgetTester tester, {List<String>? ports}) async {
      final core = FakeCore(onboarded: true);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [coreProvider.overrideWith((ref) async => core)],
          child: MaterialApp(home: DevicesPage(ports: ports)),
        ),
      );
      await tester.pumpAndSettle();
      return core;
    }

    testWidgets('Sync now: the first port, or why not', (tester) async {
      var core = await open(tester, ports: ['/dev/ttyACM1', '/dev/ttyACM2']);
      expect(find.textContaining('No puck paired yet'), findsOneWidget);
      await tester.tap(find.byTooltip('Sync now'));
      await tester.pump();
      expect(core.submitted.single, {'usb': '/dev/ttyACM1'});
      expect(find.text('Syncing…'), findsOneWidget);
      // Shown, then its time out (counted once it has slid in), then gone.
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      core.onSubmit = (_, _) async =>
          throw CoreException(CoreStatus.io, 'io', 'the port is busy');
      await tester.tap(find.byTooltip('Sync now'));
      await tester.pumpAndSettle();
      expect(find.text('the port is busy'), findsOneWidget);
      // Shown, then its time out (counted once it has slid in), then gone.
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      core = await open(tester, ports: const []);
      await tester.tap(find.byTooltip('Sync now'));
      await tester.pump();
      expect(find.text('No puck found: is it plugged in?'), findsOneWidget);
      expect(core.submitted, isEmpty);
    });

    testWidgets('Pair a puck opens the wizard', (tester) async {
      await open(tester, ports: const ['/dev/ttyACM0']);
      await tester.tap(find.text('Pair a puck'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Hold its button'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Hold its button'), findsNothing);
    });

    testWidgets('a list that fails says so', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith(
              (ref) async => FakeCore(onboarded: true)
                ..devicesFail = CoreException(CoreStatus.io, 'io', 'locked'),
            ),
          ],
          child: const MaterialApp(home: DevicesPage(ports: [])),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't list the pucks"), findsOneWidget);
    });
  });

  testWidgets('pairing: the port picked, and events before the job id', (
    tester,
  ) async {
    final core = FakeCore(onboarded: true);
    // The core's first event can come before submit returns the job.
    core.onSubmit = (_, _) async {
      core.emit({
        'type': 'pairing.sas',
        'job': 7,
        'colours': ['red', 'blue', 'green', 'cyan'],
      });
      await pumpEventQueue();
      return 7;
    };
    await tester.pumpWidget(
      ProviderScope(
        overrides: [coreProvider.overrideWith((ref) async => core)],
        child: const MaterialApp(
          home: PairDialog(ports: ['/dev/ttyACM0', '/dev/ttyACM1']),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownMenu<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('/dev/ttyACM1').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pair'));
    await tester.pump();
    await tester.pump();
    expect(core.submitted.single['usb'], '/dev/ttyACM1');
    await tester.pumpAndSettle();
    expect(find.text("Press the puck's button"), findsOneWidget);
  });

  test('USB ports: by system, sorted, and none when it can\'t look', () {
    final dev = Directory.systemTemp.createTempSync('micnote_dev');
    addTearDown(() => dev.deleteSync(recursive: true));
    for (final n in ['ttyUSB0', 'ttyACM1', 'ttyACM0', 'cu.usbmodem1', 'null']) {
      File('${dev.path}/$n').createSync();
    }
    List<String> names(List<String> l) => [
      for (final p in l) p.split('/').last,
    ];
    expect(names(likelyUsbPorts(os: 'linux', dev: dev.path)), [
      'ttyACM0',
      'ttyACM1',
      'ttyUSB0',
    ]);
    expect(names(likelyUsbPorts(os: 'macos', dev: dev.path)), ['cu.usbmodem1']);
    expect(likelyUsbPorts(os: 'windows', dev: dev.path), isEmpty);
    expect(likelyUsbPorts(os: 'linux', dev: '${dev.path}/missing'), isEmpty);
    expect(likelyUsbPorts(), isA<List<String>>(), reason: "this computer's");
  });

  testWidgets('why the core didn\'t open, in plain words', (tester) async {
    Future<void> failWith(Object error) async {
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [coreProvider.overrideWith((ref) async => throw error)],
          child: const MicnoteApp(),
        ),
      );
      await tester.pumpAndSettle();
    }

    await failWith(CoreException(CoreStatus.io, 'io', 'disk'));
    expect(find.textContaining("store didn't open"), findsOneWidget);
    await failWith(StateError('no keyring'));
    expect(find.textContaining('keyring service'), findsOneWidget);
  });

  testWidgets('a mid-sized window: the list beside what was said', (
    tester,
  ) async {
    TestWidgetsFlutterBinding
        .instance
        .platformDispatcher
        .views
        .first
        .physicalSize = const Size(
      900,
      900,
    );
    await tester.pumpWidget(app(FakeCore(onboarded: true)));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.graphic_eq), findsOneWidget, reason: 'still');
    expect(find.text('Email Jeff about the budget.'), findsOneWidget);
  });

  testWidgets('the inbox says when it can\'t read something', (tester) async {
    final core = FakeCore(onboarded: true)
      ..transcriptFails = CoreException(CoreStatus.io, 'io', 'bad page')
      ..actionsFail = true;
    await tester.pumpWidget(app(core));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.graphic_eq));
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't read it"), findsOneWidget);
    expect(find.textContaining("Couldn't list them"), findsOneWidget);
    core.searchFails = CoreException(CoreStatus.io, 'io', 'no index');
    await tester.enterText(find.byType(SearchBar), 'budg');
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't search"), findsOneWidget);
  });

  testWidgets('the inbox says when the recordings can\'t be listed', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        FakeCore(onboarded: true)
          ..recordingsFail = CoreException(CoreStatus.io, 'io', 'locked'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't list the recordings"), findsOneWidget);
  });

  group('the player bar', () {
    Future<(FakeCore, FakeAudioOut, File)> open(WidgetTester tester) async {
      final dir = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('micnote_bar'),
      ))!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/1.opus')..writeAsStringSync('OggS');
      final core = FakeCore(onboarded: true)..audioPath = file.path;
      final audio = FakeAudioOut();
      await tester.pumpWidget(app(core, audio: audio));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.graphic_eq));
      await tester.pumpAndSettle();
      return (core, audio, file);
    }

    testWidgets('a spinner while the core decrypts', (tester) async {
      final (core, audio, _) = await open(tester);
      core.audioGate = Completer();
      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      core.audioGate!.complete();
      await tester.pumpAndSettle();
      expect(audio.opened, isNotNull);
    });

    testWidgets('closed while the core decrypts: nothing more happens', (
      tester,
    ) async {
      final (core, audio, _) = await open(tester);
      core.audioGate = Completer();
      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      core.audioGate!.complete();
      await tester.pump();
      expect(audio.opened, isNull);

      // And a failure that comes after it closed isn't shown anywhere.
      final (core2, _, _) = await open(tester);
      core2
        ..audioGate = Completer()
        ..audioPath = null;
      await tester.tap(find.byTooltip('Play'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      core2.audioGate!.complete();
      await tester.pump();
    });

    testWidgets('tried again after the player failed: a fresh one', (
      tester,
    ) async {
      final (_, audio, _) = await open(tester);
      audio.openFails = StateError('no audio device');
      await tester.tap(find.byTooltip('Play'));
      await tester.pumpAndSettle();
      expect(find.textContaining('no audio device'), findsOneWidget);
      audio.openFails = null;
      await tester.tap(find.byTooltip('Play'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Pause'), findsOneWidget);
    });

    testWidgets('a copy already gone when it closes is fine', (tester) async {
      final (_, audio, file) = await open(tester);
      await tester.tap(find.byTooltip('Play'));
      await tester.pumpAndSettle();
      file.deleteSync();
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      expect(audio.disposed, isTrue);
    });
  });

  group('refreshing on the core\'s events', () {
    late FakeCore core;
    late ProviderContainer c;

    setUp(() {
      core = FakeCore(onboarded: true);
      c = ProviderContainer(
        overrides: [coreProvider.overrideWith((ref) async => core)],
        retry: (_, _) => null, // an error is the answer, not tried again
      );
      addTearDown(c.dispose);
    });

    /// How many times [method] is called while [events] arrive, with the
    /// provider kept alive by [keep] and read by [read].
    Future<int> calls(
      void Function() keep,
      Future<Object?> Function() read,
      String method,
      List<Map<String, Object?>> events,
    ) async {
      keep();
      await read();
      final before = core.calls.where((m) => m == method).length;
      for (final e in events) {
        core.emit(e);
        await pumpEventQueue();
        await read();
      }
      return core.calls.where((m) => m == method).length - before;
    }

    test('recordings', () async {
      Future<int> n(List<Map<String, Object?>> e) => calls(
        () => c.listen(recordingsProvider, (_, _) {}),
        () => c.read(recordingsProvider.future),
        'recordings.list@1',
        e,
      );
      expect(
        await n([
          {'type': 'recording.new'},
          {'type': 'transcript.ready'},
          {'type': 'items.ready'},
        ]),
        3,
      );
      expect(
        await n([
          {'type': 'job.progress'},
        ]),
        0,
      );
    });

    test('a transcript: only its own recording\'s', () async {
      final p = transcriptProvider(1);
      Future<int> n(List<Map<String, Object?>> e) => calls(
        () => c.listen(p, (_, _) {}),
        () => c.read(p.future),
        'transcripts.get@1',
        e,
      );
      expect(
        await n([
          {'type': 'transcript.ready', 'recording': 1},
        ]),
        1,
      );
      expect(
        await n([
          {'type': 'transcript.ready', 'recording': 2},
          {'type': 'items.ready', 'recording': 1},
        ]),
        0,
      );
    });

    test(
      'a transcript not there yet is null; other errors are errors',
      () async {
        core.transcriptFails = CoreException(
          CoreStatus.notFound,
          'not_found',
          'none yet',
        );
        expect(await c.read(transcriptProvider(1).future), isNull);
        core.transcriptFails = CoreException(CoreStatus.io, 'io', 'bad');
        c.listen(transcriptProvider(2), (_, _) {});
        await expectLater(
          c.read(transcriptProvider(2).future),
          throwsA(isA<CoreException>()),
        );
      },
    );

    test('a recording\'s actions', () async {
      final p = actionsProvider(1);
      Future<int> n(List<Map<String, Object?>> e) => calls(
        () => c.listen(p, (_, _) {}),
        () => c.read(p.future),
        'actions.list@1',
        e,
      );
      expect(
        await n([
          {'type': 'items.ready'},
          {'type': 'action.drafted'},
          {'type': 'action.changed'},
        ]),
        3,
      );
      expect(
        await n([
          {'type': 'job.progress'},
        ]),
        0,
      );
    });

    test('the pucks: paired, or a sync done', () async {
      Future<int> n(List<Map<String, Object?>> e) => calls(
        () => c.listen(devicesProvider, (_, _) {}),
        () => c.read(devicesProvider.future),
        'devices.list@1',
        e,
      );
      expect(
        await n([
          {'type': 'device.paired'},
          {'type': 'job.done', 'kind': 'sync'},
        ]),
        2,
      );
      expect(
        await n([
          {'type': 'job.done', 'kind': 'transcribe'},
          {'type': 'job.progress'},
        ]),
        0,
      );
    });

    test('search results, when a transcript arrives', () async {
      c.read(searchTextProvider.notifier).set('budg');
      Future<int> n(List<Map<String, Object?>> e) => calls(
        () => c.listen(searchResultsProvider, (_, _) {}),
        () => c.read(searchResultsProvider.future),
        'search.query@1',
        e,
      );
      expect(
        await n([
          {'type': 'transcript.ready'},
        ]),
        1,
      );
      expect(
        await n([
          {'type': 'items.ready'},
        ]),
        0,
      );
    });
  });

  testWidgets('models: a missing one\'s address is copied; a list that fails', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          coreProvider.overrideWith((ref) async => FakeCore(onboarded: true)),
        ],
        child: const MaterialApp(home: Scaffold(body: ModelsSection())),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Copy its download address'));
    await tester.pumpAndSettle();
    expect(copied, 'https://example.org/q.gguf');

    await tester.pumpWidget(
      ProviderScope(
        key: UniqueKey(),
        overrides: [
          modelsProvider.overrideWith(
            (ref) async => throw StateError('no manifest'),
          ),
        ],
        child: const MaterialApp(home: Scaffold(body: ModelsSection())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't list the models"), findsOneWidget);
  });

  testWidgets('models: downloading one, cancelling, a failure, done', (
    tester,
  ) async {
    final fake = _FakeDownloader();
    final core = FakeCore(onboarded: true);
    String? picked;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          coreProvider.overrideWith((ref) async => core),
          modelDownloaderProvider.overrideWithValue((dir) {
            fake.dir = dir;
            return fake;
          }),
          modelFilePickerProvider.overrideWithValue(() async => picked),
        ],
        child: const MaterialApp(home: Scaffold(body: ModelsSection())),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pump();
    expect(fake.dir, '/models');
    expect(fake.got?.id, 'qwen');
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    fake.progress!(0, 0); // size not known yet: a moving bar
    await tester.pump();
    fake.progress!(1000000000, 3032000000);
    await tester.pump();
    expect(find.textContaining('1000 MB of 3032 MB'), findsOneWidget);
    // A second start while one runs does nothing.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ModelsSection)),
    );
    await container.read(modelDownloadsProvider.notifier).start({
      'id': 'qwen',
      'file': 'q.gguf',
      'url': 'u',
      'sha256': 's',
      'bytes': 1,
    }, '/models');
    expect(fake.starts, 1);

    // Cancel: stops at the next piece; the tile offers Download again.
    await tester.tap(find.text('Cancel'));
    expect(fake.cancelled!(), isTrue);
    fake.finish(false);
    await tester.pumpAndSettle();
    expect(find.text('Download'), findsOneWidget);

    // A failure is said, with Try again.
    await tester.tap(find.text('Download'));
    await tester.pump();
    fake.fail(const DownloadError('the server answered 404; try again later'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Not downloaded: the server answered 404'),
      findsOneWidget,
    );
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(fake.cancelled!(), isFalse, reason: 'a new start clears a cancel');

    // Done: the list is read again.
    final lists = core.calls.where((c) => c == 'models.list@1').length;
    fake.finish(true);
    await tester.pumpAndSettle();
    expect(core.calls.where((c) => c == 'models.list@1').length, lists + 1);
    expect(find.text('Download'), findsOneWidget, reason: 'still missing here');

    // A copy the user has: none picked, nothing happens; one picked, it's
    // copied in, with the same progress.
    await tester.tap(find.byTooltip('Use a copy you already have'));
    await tester.pumpAndSettle();
    expect(fake.starts, 3);
    picked = '/elsewhere/q.gguf';
    await tester.tap(find.byTooltip('Use a copy you already have'));
    await tester.pump();
    expect(fake.copied, '/elsewhere/q.gguf');
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    fake.finish(true);
    await tester.pumpAndSettle();
  });
}

class _FakeDownloader extends ModelDownloader {
  _FakeDownloader()
    : super(MockClient((_) async => http.Response('', 500)), '');

  String? dir;
  ModelFile? got;
  int starts = 0;
  void Function(int have, int total)? progress;
  bool Function()? cancelled;
  Completer<bool> _done = Completer();

  void finish(bool done) => _done.complete(done);
  void fail(Object e) => _done.completeError(e);

  String? copied;

  @override
  Future<bool> copyFrom(
    ModelFile m,
    String path, {
    void Function(int have, int total)? onProgress,
    bool Function()? cancelled,
  }) {
    copied = path;
    return download(m, onProgress: onProgress, cancelled: cancelled);
  }

  @override
  Future<bool> download(
    ModelFile m, {
    void Function(int have, int total)? onProgress,
    bool Function()? cancelled,
  }) {
    got = m;
    starts++;
    progress = onProgress;
    this.cancelled = cancelled;
    _done = Completer();
    return _done.future;
  }
}
