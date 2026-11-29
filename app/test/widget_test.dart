// The app's screens against a fake core: first run, the inbox's panes,
// a core that won't open, and settings.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/app.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

class FakeCore implements CoreClient {
  FakeCore({this.onboarded = false});

  bool onboarded;
  final calls = <String>[];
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
  Future<int> submit(
    String method, [
    Map<String, Object?> params = const {},
  ]) async => 1;

  @override
  bool cancel(int job) => false;

  @override
  Future<void> close() => _events.close();
}

Widget app(FakeCore core) => ProviderScope(
  overrides: [coreProvider.overrideWith((ref) async => core)],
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
}
