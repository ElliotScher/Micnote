// The action framework (stage 4 PR 3) against a fake core that keeps an
// action's life as the real one does (core/src/actions/lifecycle.hpp), and
// a scripted connector.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/actions/action.dart';
import 'package:micnote/actions/action_card.dart';
import 'package:micnote/actions/action_editor.dart';
import 'package:micnote/actions/confirm_sheet.dart';
import 'package:micnote/actions/connector.dart';
import 'package:micnote/actions/hold_button.dart';
import 'package:micnote/actions/providers.dart';
import 'package:micnote/actions/registry.dart';
import 'package:micnote/actions/runner.dart';
import 'package:micnote/security/app_lock.dart';
import 'package:micnote/security/lock_ui.dart';
import 'package:micnote/state/providers.dart';
import 'package:micnote_core/micnote_core.dart';

import 'a11y.dart';

/// The core's moves, as in lifecycle.cpp.
const _edges = {
  ('draft', 'edit'): 'editing',
  ('editing', 'edit'): 'editing',
  ('failed', 'edit'): 'editing',
  ('draft', 'confirm'): 'confirming',
  ('editing', 'confirm'): 'confirming',
  ('confirming', 'cancel'): 'editing',
  ('confirming', 'start'): 'executing',
  ('confirming', 'wait'): 'pending',
  ('pending', 'send'): 'executing',
  ('pending', 'recall'): 'confirming',
  ('executing', 'succeed'): 'done',
  ('executing', 'fail'): 'failed',
  ('executing', 'fail_retryable'): 'failed_retryable',
  ('failed_retryable', 'retry'): 'executing',
  ('failed', 'reopen'): 'editing',
  ('done', 'undo'): 'undone',
  ('draft', 'discard'): 'discarded',
  ('editing', 'discard'): 'discarded',
  ('confirming', 'discard'): 'discarded',
  ('failed', 'discard'): 'discarded',
  ('failed_retryable', 'discard'): 'discarded',
};

class LifeCore implements CoreClient {
  LifeCore({String state = 'draft', String risk = 'medium'}) {
    action = {
      'id': 1,
      'item': 1,
      'recording': 1,
      'connector': 'fake',
      'type': 'do_thing',
      'state': state,
      'revision': 1,
      'risk': risk,
      'idempotency_key': 'k',
      'last_run': null,
      'draft': {
        'connector': 'fake',
        'type': 'do_thing',
        'params': {
          'title': 'Hello',
          'to': ['a@example.com'],
          'count': 2,
        },
        'missing_fields': ['body'],
      },
    };
  }

  late Map<String, Object?> action;
  final moves = <String>[];
  final calls = <String, List<Map<String, Object?>>>{};
  final _events = StreamController<Map<String, Object?>>.broadcast();
  // Refuse this move (the core saying no).
  String? refuse;

  void emit(Map<String, Object?> e) => _events.add(e);

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  /// The `app.lock` setting.
  String? lockSetting;

  @override
  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    (calls[method] ??= []).add(params);
    switch (method) {
      case 'actions.move@1':
        final move = params['move'] as String;
        moves.add(move);
        final to = _edges[(action['state'], move)];
        if (to == null || move == refuse) {
          throw CoreException(CoreStatus.invalid, 'not_allowed', 'no $move');
        }
        if (params['rev'] != action['revision']) {
          throw CoreException(CoreStatus.invalid, 'stale_revision', 'stale');
        }
        var rev = action['revision'] as int;
        if (move == 'edit') {
          rev++;
          action['draft'] = params['draft'];
        }
        Map<String, Object?>? run = action['last_run'] as Map<String, Object?>?;
        if ({'start', 'send', 'retry'}.contains(move)) {
          run = {'outcome': null, 'result': <String, Object?>{}, 'error': null};
        } else if ({'succeed', 'fail', 'fail_retryable'}.contains(move)) {
          run = {
            'outcome': to,
            'result': params['result'] ?? <String, Object?>{},
            'error': params['error'],
          };
        }
        action = {...action, 'state': to, 'revision': rev, 'last_run': run};
        _events.add({'type': 'action.changed', 'action': 1, 'state': to});
        return {...action};
      case 'settings.get@1': // the app lock: off, unless a test says
        return {'key': params['key'], 'value': lockSetting};
      case 'planner.lookups@1':
      case 'planner.register_connector@1':
      case 'planner.fetch_result@1':
        if (refuse == method) {
          throw CoreException(CoreStatus.invalid, 'unknown_req', 'late');
        }
        return {};
    }
    throw CoreException(CoreStatus.invalid, 'unknown_method', method);
  }

  // What submit does (planner.redraft@1): a job id, or a refusal.
  Future<int> Function(String method, Map<String, Object?> params) onSubmit = (
    _,
    _,
  ) async => 9;

  @override
  Future<int> submit(String method, [Map<String, Object?> params = const {}]) {
    (calls[method] ??= []).add(params);
    return onSubmit(method, params);
  }

  @override
  bool cancel(int job) => false;

  @override
  Future<void> close() => _events.close();
}

class FakeConnector implements Connector {
  FakeConnector({this.window});

  final Duration? window;
  List<FieldError> errors = [];
  Object? fails;
  final ran = <int>[];
  final retries = <bool>[];
  Map<String, Object?>? undone;
  bool undoable = true;
  Object? undoFails;
  Object? previewFails;
  // Holds execute until completed: the sheet's "running" phase.
  Completer<void>? hold;

  @override
  String get id => 'fake';
  @override
  Map<String, Object?>? get definition => {'connector': 'fake'};
  @override
  Map<String, Fetcher> get fetchers => {
    'fake.lookup': (item) async => ['found ${item['text']}'],
    'fake.broken': (item) async => throw StateError('down'),
  };
  @override
  Duration? sendWindow(String type) => window;
  @override
  Widget? editor(ActionView a, ValueChanged<Map<String, Object?>> c) => null;
  @override
  Future<List<FieldError>> validate(ActionView a) async => errors;
  @override
  Future<ConfirmPreview> preview(ActionView a) async {
    if (previewFails case final e?) throw e;
    return ConfirmPreview(
      headline: 'Do the thing: ${a.params['title']}',
      body: const Text('the payload'),
      warnings: const ['not in your contacts'],
    );
  }

  @override
  Future<ExecutionResult> execute(ActionView a, {bool retry = false}) async {
    await hold?.future;
    ran.add(a.revision);
    retries.add(retry);
    if (fails case final f?) throw f;
    return ExecutionResult(const {'id': 7}, url: Uri.parse('https://x/7'));
  }

  @override
  bool canUndo(String type) => undoable;
  @override
  Future<void> undo(ActionView a, Map<String, Object?> result) async {
    if (undoFails case final e?) throw e;
    undone = result;
  }
}

void main() {
  group('the runner', () {
    late LifeCore core;
    late FakeConnector fake;
    late ActionRunner runner;
    late ActionMoves moves;

    Future<ActionView> confirmed() async =>
        moves.move(ActionView(core.action), 'confirm');

    void setUpWith({Duration? window}) {
      core = LifeCore();
      fake = FakeConnector(window: window);
      moves = ActionMoves(core);
      runner = ActionRunner(moves, ConnectorRegistry([fake]));
    }

    test('runs, and records what it returned', () async {
      setUpWith();
      final a = await runner.run(await confirmed());
      expect(core.moves, ['confirm', 'start', 'succeed']);
      expect(a.state, ActionStates.done);
      expect(fake.ran, [1]);
      expect(core.calls['actions.move@1']!.last['result'], {
        'id': 7,
        'url': 'https://x/7',
      });
      // And undone, with what the run returned.
      final undone = await runner.undo(a);
      expect(undone.state, ActionStates.undone);
      expect(fake.undone?['id'], 7);
    });

    test('the send window: recalled, or sent when it ends', () async {
      setUpWith(window: const Duration(seconds: 10));
      var a = await runner.run(
        await confirmed(),
        sendWindow: (d) async => false,
      );
      expect(a.state, ActionStates.confirming);
      expect(fake.ran, isEmpty, reason: 'never sent');
      Duration? asked;
      a = await runner.run(
        a,
        sendWindow: (d) async {
          asked = d;
          return true;
        },
      );
      expect(asked, const Duration(seconds: 10));
      expect(core.moves, [
        'confirm',
        'wait',
        'recall',
        'wait',
        'send',
        'succeed',
      ]);
      expect(a.state, ActionStates.done);
      // No window shown: it goes ahead.
      setUpWith(window: const Duration(seconds: 1));
      expect((await runner.run(await confirmed())).state, ActionStates.done);
    });

    test('failures: retryable, or not', () async {
      setUpWith();
      fake.fails = const RetryableError('timed out');
      var a = await runner.run(await confirmed());
      expect(a.state, ActionStates.failedRetryable);
      expect(core.calls['actions.move@1']!.last['error'], 'timed out');
      fake.fails = null;
      a = await runner.retry(a);
      expect(a.state, ActionStates.done);
      expect(fake.retries, [false, true], reason: 'the retry says so');

      setUpWith();
      fake.fails = StateError('bad request');
      a = await runner.run(await confirmed());
      expect(a.state, ActionStates.failed);
      expect(core.moves.last, 'fail');
    });

    test(
      'checked again before running; back to editing if not valid',
      () async {
        setUpWith();
        fake.errors = [const FieldError('to', 'no such address')];
        await expectLater(
          runner.run(await confirmed()),
          throwsA(
            isA<NotValid>().having((e) => '$e', 'why', 'no such address'),
          ),
        );
        expect(core.moves, ['confirm', 'cancel']);
        expect(fake.ran, isEmpty);
      },
    );

    test('a report the core refuses is not taken for a failed run', () async {
      setUpWith();
      core.refuse = 'succeed';
      await expectLater(
        runner.run(await confirmed()),
        throwsA(isA<CoreException>()),
      );
      expect(core.moves, isNot(contains('fail')));
    });

    test('without the connector, or its undo, it says so', () async {
      core = LifeCore();
      moves = ActionMoves(core);
      runner = ActionRunner(moves, ConnectorRegistry(const []));
      await expectLater(
        runner.run(ActionView(core.action)),
        throwsA(isA<StateError>()),
      );
      setUpWith();
      fake.undoable = false;
      final a = await runner.run(await confirmed());
      await expectLater(runner.undo(a), throwsA(isA<StateError>()));
    });
  });

  test('an edit lists what is still missing', () async {
    final core = LifeCore();
    final moves = ActionMoves(core);
    var a = await moves.edit(ActionView(core.action), {
      'title': 'Hi',
      'body': '  ',
    });
    expect(a.revision, 2);
    expect(a.missingFields, ['body']);
    a = await moves.edit(a, {'title': 'Hi', 'body': 'Text'});
    expect(a.missingFields, isEmpty);
    await expectLater(
      moves.edit(ActionView({...core.action, 'revision': 1}), {}),
      throwsA(
        isA<CoreException>().having((e) => e.code, 'code', 'stale_revision'),
      ),
    );
  });

  test('the registry registers, declares and answers lookups', () async {
    final core = LifeCore();
    final registry = ConnectorRegistry([FakeConnector()]);
    expect(registry.all.single.id, 'fake');
    await registry.attach(core);
    expect(core.calls['planner.register_connector@1']!.single['definition'], {
      'connector': 'fake',
    });
    expect(core.calls['planner.lookups@1']!.single['fetchers'], [
      'fake.broken',
      'fake.lookup',
    ]);
    core
      ..emit({
        'type': 'planner.fetch',
        'req': 1,
        'fetcher': 'fake.lookup',
        'item': {'text': 'Jeff'},
      })
      ..emit({'type': 'planner.fetch', 'req': 2, 'fetcher': 'fake.broken'})
      ..emit({'type': 'planner.fetch', 'req': 3, 'fetcher': 'nobody'})
      ..emit({'type': 'job.done'});
    await pumpEventQueue();
    final answers = {
      for (final a in core.calls['planner.fetch_result@1']!) a['req']: a,
    };
    expect(answers[1]!['result'], ['found Jeff']);
    expect(answers[2]!['error'], contains('down'));
    expect(answers[3]!['error'], contains('no lookup nobody'));
    // A late answer is refused by the core: nothing breaks.
    core.refuse = 'planner.fetch_result@1';
    core.emit({'type': 'planner.fetch', 'req': 4, 'fetcher': 'fake.lookup'});
    await pumpEventQueue();
    // Detached: no more answers.
    await registry.detach();
    core.emit({'type': 'planner.fetch', 'req': 5, 'fetcher': 'fake.lookup'});
    await pumpEventQueue();
    expect(core.calls['planner.fetch_result@1']!.length, 4);
  });

  group('screens', () {
    Future<(LifeCore, FakeConnector)> pumpCard(
      WidgetTester tester, {
      String state = 'draft',
      String risk = 'medium',
      Duration? window,
      bool registered = true,
      FakeConnector? connector,
      String? lock,
      SystemAuth? system,
    }) async {
      final core = LifeCore(state: state, risk: risk)..lockSetting = lock;
      final fake = connector ?? FakeConnector(window: window);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            connectorsProvider.overrideWith(
              (ref) async => registered ? [fake] : const <Connector>[],
            ),
            if (system != null) systemAuthProvider.overrideWithValue(system),
          ],
          child: MaterialApp(
            home: Scaffold(
              // Rebuilt from the core's copy on action.changed, as the
              // inbox is.
              body: StreamBuilder(
                stream: core.events,
                builder: (context, _) => ListView(
                  children: [ActionCard(action: ActionView(core.action))],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (core, fake);
    }

    testWidgets('hold to confirm: a tap does nothing, holding does', (
      tester,
    ) async {
      var confirmed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: HoldToConfirmButton(
                label: 'Hold to send',
                onConfirmed: () => confirmed++,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Hold to send'));
      await tester.pumpAndSettle();
      expect(confirmed, 0);
      final g = await tester.startGesture(
        tester.getCenter(find.text('Hold to send')),
      );
      await tester.pump(const Duration(milliseconds: 700));
      await g.up(); // let go early
      await tester.pumpAndSettle();
      expect(confirmed, 0);
      final h = await tester.startGesture(
        tester.getCenter(find.text('Hold to send')),
      );
      for (var i = 0; i < 17; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await h.up();
      await tester.pumpAndSettle();
      expect(confirmed, 1);
    });

    testWidgets('review, confirm, done', (tester) async {
      final (core, fake) = await pumpCard(tester);
      expect(find.text('Draft'), findsOneWidget);
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(find.text('Do the thing: Hello'), findsOneWidget);
      expect(find.text('not in your contacts'), findsOneWidget);
      await checkAccessibility(tester);
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Done.'), findsOneWidget);
      expect(fake.ran, [1]);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(core.action['state'], 'done');
    });

    testWidgets('high risk is held; Back cancels', (tester) async {
      final (core, _) = await pumpCard(tester, risk: 'high');
      expect(find.byIcon(Icons.priority_high), findsOneWidget);
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm'), findsNothing);
      expect(find.byType(HoldToConfirmButton), findsOneWidget);
      await checkAccessibility(tester);
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(core.moves, ['confirm', 'cancel']);
      expect(core.action['state'], 'editing');
    });

    testWidgets('high risk with the lock on: unlocked first, or not done', (
      tester,
    ) async {
      final system = _System();
      final (core, fake) = await pumpCard(
        tester,
        risk: 'high',
        lock: 'system',
        system: system,
      );
      Future<void> hold() async {
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        final g = await tester.startGesture(
          tester.getCenter(find.byType(HoldToConfirmButton)),
        );
        for (var i = 0; i < 17; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await g.up();
        await tester.pumpAndSettle();
      }

      await hold();
      expect(system.asked, ['Confirm fake.do_thing']);
      expect(find.text("Not done: Micnote wasn't unlocked."), findsOneWidget);
      expect(fake.ran, isEmpty);
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      system.says = true;
      await hold();
      expect(find.text('Done.'), findsOneWidget);
      expect(fake.ran, [1]);
      expect(core.action['state'], 'done');
    });

    testWidgets('the send window counts down, and Undo recalls it', (
      tester,
    ) async {
      final (core, fake) = await pumpCard(
        tester,
        window: const Duration(seconds: 3),
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Sending in 3 s…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Sending in 2 s…'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Not sent: you pressed Undo.'), findsOneWidget);
      expect(fake.ran, isEmpty);
      expect(core.action['state'], 'confirming');
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      // Reviewed again (already confirming) and left to send.
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('Done.'), findsOneWidget);
      expect(fake.ran, [1]);
    });

    testWidgets('a failure, a refusal and a failed check are shown', (
      tester,
    ) async {
      final (core, fake) = await pumpCard(tester);
      fake.fails = const RetryableError('timed out');
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(
        find.text('Not done yet: timed out. You can try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      fake.errors = [const FieldError('to', 'unknown address')];
      core.action = {...core.action, 'state': 'editing'};
      core.emit({'type': 'action.changed'});
      await tester.pumpAndSettle();
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Not done: unknown address'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      // The core refusing a move shows as a message.
      core.refuse = 'discard';
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(find.text('no discard'), findsOneWidget);
    });

    testWidgets('a failed run, then its state\'s buttons', (tester) async {
      final (core, _) = await pumpCard(tester, state: 'failed_retryable');
      expect(find.text('Not done yet'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Edit'), findsNothing);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(core.moves, ['retry', 'succeed']);
    });

    testWidgets('done: Undo when the connector can', (tester) async {
      final (core, fake) = await pumpCard(tester, state: 'done');
      expect(find.text('Review'), findsNothing);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(core.moves, ['undo']);
      expect(fake.undone, isNotNull);
    });

    testWidgets('editing saves as you type, and when it closes', (
      tester,
    ) async {
      final core = LifeCore();
      final tools = ActionTools(
        ActionMoves(core),
        ActionRunner(ActionMoves(core), ConnectorRegistry(const [])),
        ConnectorRegistry(const []),
      );
      ActionView? closed;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => closed = await showActionEditor(
                context,
                ActionView(core.action),
                tools,
                debounce: const Duration(milliseconds: 100),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Still needed'), findsOneWidget);
      expect(
        find.text('count: 2'),
        findsOneWidget,
        reason: 'shown, not edited',
      );
      await tester.enterText(find.widgetWithText(TextField, 'body'), 'Hi');
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      expect(find.text('Saved'), findsOneWidget);
      expect(core.moves, ['edit']);
      final saved = core.calls['actions.move@1']!.last['draft']! as Map;
      expect((saved['params'] as Map)['body'], 'Hi');
      expect(saved['missing_fields'], isEmpty);
      // A list, one per line; then closed before the pause ends: saved too.
      await tester.enterText(
        find.widgetWithText(TextField, 'to'),
        'a@example.com\n\n b@example.com ',
      );
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(core.moves, ['edit', 'edit']);
      expect(closed?.revision, 3);
      expect(closed?.params['to'], ['a@example.com', 'b@example.com']);
    });

    testWidgets('a save the core refuses is said, and tried again', (
      tester,
    ) async {
      final core = LifeCore(state: 'confirming');
      final tools = ActionTools(
        ActionMoves(core),
        ActionRunner(ActionMoves(core), ConnectorRegistry(const [])),
        ConnectorRegistry(const []),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ActionEditor(
              action: ActionView(core.action),
              tools: tools,
              debounce: const Duration(milliseconds: 10),
            ),
          ),
        ),
      );
      await tester.enterText(find.widgetWithText(TextField, 'title'), 'X');
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pumpAndSettle();
      expect(find.text("Couldn't save: no edit"), findsOneWidget);
    });
    testWidgets('Edit opens the editor; closing unchanged saves nothing', (
      tester,
    ) async {
      final (core, _) = await pumpCard(tester);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.text('fake · do_thing'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(core.moves, isEmpty, reason: 'nothing changed');
    });

    testWidgets('a rewrite saves first, asks the planner, and closes', (
      tester,
    ) async {
      final (core, _) = await pumpCard(tester);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'body'), 'Hi');
      await tester.tap(find.text('Shorter'));
      await tester.pumpAndSettle();
      expect(core.moves, ['edit'], reason: 'the typing is saved first');
      expect(core.calls['planner.redraft@1']!.single, {
        'action': 1,
        'instruction': 'Make it shorter.',
      });
      expect(find.text('fake · do_thing'), findsNothing);
      // Refused: the editor stays open and says so.
      core.onSubmit = (_, _) async =>
          throw CoreException(CoreStatus.model, 'busy', 'the planner is busy');
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Friendlier'));
      await tester.pumpAndSettle();
      expect(
        find.text("Couldn't rewrite: the planner is busy"),
        findsOneWidget,
      );
    });

    testWidgets('an error that is not the core\'s is shown too', (
      tester,
    ) async {
      final fake = FakeConnector()..undoFails = StateError('gone already');
      await pumpCard(tester, state: 'done', connector: fake);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Bad state: gone already'), findsOneWidget);
    });

    testWidgets('the sheet: no connector', (tester) async {
      await pumpCard(tester, registered: false);
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(find.text("This app can't do fake actions yet."), findsOneWidget);
      expect(find.text('Confirm'), findsNothing);
      expect(find.byType(HoldToConfirmButton), findsNothing);
    });

    testWidgets('the sheet: a preview that fails', (tester) async {
      await pumpCard(
        tester,
        connector: FakeConnector()..previewFails = StateError('no contacts'),
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      expect(find.text("Couldn't show it: Bad state: no contacts"), findsOne);
    });

    testWidgets('the sheet: Back refused, running, a refused run, failed', (
      tester,
    ) async {
      final hold = Completer<void>();
      final (core, fake) = await pumpCard(
        tester,
        connector: FakeConnector()..hold = hold,
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      core.refuse = 'cancel';
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.text('no cancel'), findsOneWidget);
      core.refuse = null;
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      hold.complete();
      await tester.pumpAndSettle();
      expect(find.text('Done.'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // The core refusing the start: said, not taken for a failed run.
      core.action = {...core.action, 'state': 'confirming'};
      core.refuse = 'start';
      core.emit({'type': 'action.changed'});
      await tester.pumpAndSettle();
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Not done: no start'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // A failure that can't be retried.
      core.refuse = null;
      fake.fails = StateError('bad request');
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Failed: Bad state: bad request.'), findsOneWidget);
    });

    testWidgets('the sheet torn down in the send window recalls it', (
      tester,
    ) async {
      final (core, fake) = await pumpCard(
        tester,
        window: const Duration(seconds: 5),
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Sending in 5 s…'), findsOneWidget);
      // The screen goes (the app closing): the window ends as Undo would.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
      expect(fake.ran, isEmpty);
      expect(core.moves, ['confirm', 'wait', 'recall']);
    });

    group('keyboard', () {
      Future<void> ctrlEnter(WidgetTester tester, {bool up = true}) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        if (up) await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      }

      testWidgets('Ctrl+Enter confirms; Esc closes at the end', (tester) async {
        final (core, fake) = await pumpCard(tester);
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Ctrl+Enter'), findsOneWidget);
        // Enter alone, or another key with Ctrl, does nothing.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.pumpAndSettle();
        expect(fake.ran, isEmpty);
        await ctrlEnter(tester);
        await tester.pumpAndSettle();
        expect(find.text('Done.'), findsOneWidget);
        expect(fake.ran, [1]);
        // Done: Ctrl+Enter again does nothing; Esc closes.
        await ctrlEnter(tester);
        await tester.pumpAndSettle();
        expect(fake.ran, [1]);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Done.'), findsNothing);
        expect(core.action['state'], 'done');
      });

      testWidgets('high risk: Ctrl+Enter has to be held', (tester) async {
        final (_, fake) = await pumpCard(tester, risk: 'high');
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Or hold Ctrl+Enter'), findsOneWidget);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 600));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter); // too soon
        await tester.pumpAndSettle();
        expect(fake.ran, isEmpty);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        for (var i = 0; i < 17; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pumpAndSettle();
        expect(find.text('Done.'), findsOneWidget);
        // Letting go after the sheet moved on is harmless.
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(fake.ran, [1]);
      });

      testWidgets('Esc goes back while reviewing, and is Undo in the window', (
        tester,
      ) async {
        final (core, fake) = await pumpCard(
          tester,
          window: const Duration(seconds: 3),
        );
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(core.moves, ['confirm', 'cancel']);
        expect(core.action['state'], 'editing');

        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        await ctrlEnter(tester);
        await tester.pump();
        await tester.pump();
        expect(find.text('Sending in 3 s…'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Not sent: you pressed Undo.'), findsOneWidget);
        expect(fake.ran, isEmpty);
      });

      testWidgets('Esc while it runs does nothing', (tester) async {
        final hold = Completer<void>();
        final (_, fake) = await pumpCard(
          tester,
          connector: FakeConnector()..hold = hold,
        );
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        await ctrlEnter(tester);
        await tester.pump();
        await tester.pump();
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        hold.complete();
        await tester.pumpAndSettle();
        expect(find.text('Done.'), findsOneWidget);
        expect(fake.ran, [1]);
      });

      testWidgets('no connector: Ctrl+Enter does nothing', (tester) async {
        await pumpCard(tester, registered: false);
        await tester.tap(find.text('Review'));
        await tester.pumpAndSettle();
        await ctrlEnter(tester);
        await tester.pumpAndSettle();
        expect(find.text("This app can't do fake actions yet."), findsOne);
      });

      testWidgets('on Apple platforms it is ⌘+Enter', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        try {
          final (_, fake) = await pumpCard(tester);
          await tester.tap(find.text('Review'));
          await tester.pumpAndSettle();
          expect(ConfirmSheet.shortcutName, '⌘+Enter');
          expect(find.byTooltip('⌘+Enter'), findsOneWidget);
          await ctrlEnter(tester); // Ctrl isn't it there
          await tester.pumpAndSettle();
          expect(fake.ran, isEmpty);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
          await tester.pumpAndSettle();
          expect(fake.ran, [1]);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });

      testWidgets('the hold button: Tab to it, hold Space', (tester) async {
        var confirmed = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  const TextField(),
                  HoldToConfirmButton(
                    label: 'Hold to send',
                    onConfirmed: () => confirmed++,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.tap(find.byType(TextField));
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        // Other keys aren't the button's.
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space); // too soon
        await tester.pumpAndSettle();
        expect(confirmed, 0);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        for (var i = 0; i < 17; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          // The key repeating while held.
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(confirmed, 1);
        // Focus moving away mid-hold lets go.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.byType(TextField));
        await tester.pump(const Duration(seconds: 2));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(confirmed, 1);
      });
    });

    testWidgets('a hold the system cancels does not confirm', (tester) async {
      var confirmed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: HoldToConfirmButton(
                label: 'Hold',
                onConfirmed: () => confirmed++,
              ),
            ),
          ),
        ),
      );
      final g = await tester.startGesture(tester.getCenter(find.text('Hold')));
      await tester.pump(const Duration(milliseconds: 500));
      await g.cancel();
      await tester.pump(const Duration(seconds: 2));
      expect(confirmed, 0);
    });
  });

  test('an action\'s fields, and its risk', () {
    final a = ActionView({
      'id': 1,
      'item': 4,
      'recording': 9,
      'confirmed_revision': 3,
      'author': 'user',
      'risk': 'low',
    });
    expect(
      (a.item, a.recording, a.confirmedRevision, a.author),
      (4, 9, 3, 'user'),
    );
    expect(a.risk, Risk.low);
    expect(ActionView({'risk': 'odd'}).risk, isNull);
    expect(ActionView(const {}).author, '');
  });

  test('every state has a label', () {
    expect(
      [
        for (final s in [
          ActionStates.executing,
          ActionStates.failed,
          ActionStates.discarded,
          'something_new',
        ])
          ActionCard.stateLabel(s),
      ],
      ['Running', 'Failed', 'Discarded', 'something_new'],
    );
  });
}

class _System implements SystemAuth {
  bool says = false;
  final asked = <String>[];

  @override
  Future<bool> available() async => true;

  @override
  Future<bool> authenticate(String reason) async {
    asked.add(reason);
    return says;
  }
}
