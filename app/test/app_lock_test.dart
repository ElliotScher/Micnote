// The app lock (stage 7 §4.5): the PIN's hashing and back-off, the system
// prompt through local_auth, the lock screen the router shows, the Settings
// switch, and the unlock before a high-risk action.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:local_auth_platform_interface/local_auth_platform_interface.dart';
import 'package:micnote/actions/action.dart';
import 'package:micnote/actions/providers.dart';
import 'package:micnote/actions/registry.dart';
import 'package:micnote/actions/runner.dart';
import 'package:micnote/connectors/credentials.dart';
import 'package:micnote/connectors/providers.dart';
import 'package:micnote/features/settings/settings_page.dart';
import 'package:micnote/security/app_lock.dart';
import 'package:micnote/security/lock_ui.dart';
import 'package:micnote/state/providers.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'widget_test.dart' show FakeCore, app;

class FakeSystem implements SystemAuth {
  bool there = true;
  bool says = true;
  final asked = <String>[];

  @override
  Future<bool> available() async => there;

  @override
  Future<bool> authenticate(String reason) async {
    asked.add(reason);
    return says;
  }
}

class FakeLocalAuth extends LocalAuthPlatform with MockPlatformInterfaceMixin {
  Object? supported = true; // or an exception to throw
  Object? result = true;
  String? reason;

  @override
  Future<bool> isDeviceSupported() async =>
      supported is bool ? supported! as bool : throw supported!;

  @override
  Future<bool> authenticate({
    required String localizedReason,
    required Iterable<AuthMessages> authMessages,
    AuthenticationOptions options = const AuthenticationOptions(),
  }) async {
    reason = localizedReason;
    return result is bool ? result! as bool : throw result!;
  }
}

AppLock _lock(FakeCore core, {DateTime Function()? now, FakeSystem? system}) =>
    AppLock(
      core: core,
      credentials: MemoryCredentialStore(),
      system: system ?? FakeSystem(),
      now: now,
      iterations: 10,
    );

void main() {
  group('the lock itself', () {
    test('PBKDF2-HMAC-SHA256 matches RFC 7914 §11', () {
      expect(
        AppLock.pbkdf2('passwd'.codeUnits, 'salt'.codeUnits, 1),
        _hex(
          '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc',
        ),
      );
    });

    test('off, then a PIN: right, wrong, and the wait after five', () async {
      var clock = DateTime(2026, 12, 10);
      final core = FakeCore(onboarded: true);
      final lock = _lock(core, now: () => clock);
      expect(await lock.kind(), isNull);
      await lock.enablePin('2468');
      expect(await lock.kind(), LockKind.pin);
      expect(core.settings['app.lock'], 'pin');
      final stored = await lock.credentials.read(AppLock.pinKey);
      expect(stored, startsWith(r'pbkdf2-sha256$10$'));
      expect(stored, isNot(contains('2468')));
      expect(await lock.checkPin('2468'), isTrue);
      for (var i = 0; i < 4; i++) {
        expect(await lock.checkPin('0000'), isFalse);
        expect(lock.wait, Duration.zero);
      }
      expect(await lock.checkPin('0000'), isFalse); // the fifth
      expect(lock.wait, const Duration(seconds: 30));
      // Waiting: even the right PIN isn't tried.
      expect(await lock.checkPin('2468'), isFalse);
      clock = clock.add(const Duration(seconds: 31));
      expect(lock.wait, Duration.zero);
      expect(await lock.checkPin('1111'), isFalse); // the sixth: 60 s
      expect(lock.wait, const Duration(seconds: 60));
      clock = clock.add(const Duration(hours: 1));
      expect(await lock.checkPin('2468'), isTrue);
      expect(lock.wait, Duration.zero, reason: 'reset by the right one');
      // Capped at 15 minutes.
      for (var i = 0; i < 12; i++) {
        clock = clock.add(const Duration(hours: 1));
        await lock.checkPin('0000');
      }
      expect(lock.wait, const Duration(minutes: 15));
    });

    test('a PIN that is too short, or not digits, is refused', () async {
      final lock = _lock(FakeCore(onboarded: true));
      expect(AppLock.validPin('123'), isFalse);
      expect(AppLock.validPin('12a4'), isFalse);
      expect(AppLock.validPin('1234'), isTrue);
      expect(() => lock.enablePin('12'), throwsArgumentError);
    });

    test('a stored hash that is missing or odd never unlocks', () async {
      final core = FakeCore(onboarded: true)..settings['app.lock'] = 'pin';
      final lock = _lock(core);
      expect(await lock.checkPin('1234'), isFalse);
      await lock.credentials.write(AppLock.pinKey, r'md5$1$x$y');
      expect(await lock.checkPin('1234'), isFalse);
      await lock.credentials.write(AppLock.pinKey, 'garbage');
      expect(await lock.checkPin('1234'), isFalse);
      // A hash of another length.
      await lock.credentials.write(
        AppLock.pinKey,
        'pbkdf2-sha256\$10\$${base64.encode([1, 2])}\$${base64.encode([3])}',
      );
      expect(await lock.checkPin('1234'), isFalse);
    });

    test('the system prompt: on only once it worked; off', () async {
      final system = FakeSystem()..says = false;
      final core = FakeCore(onboarded: true);
      final lock = _lock(core, system: system);
      expect(await lock.enableSystem('Turn on'), isFalse);
      expect(await lock.kind(), isNull);
      system.says = true;
      expect(await lock.enableSystem('Turn on'), isTrue);
      expect(await lock.kind(), LockKind.system);
      expect(system.asked, ['Turn on', 'Turn on']);
      await lock.disable();
      expect(await lock.kind(), isNull);
      core.settings['app.lock'] = 'something new';
      expect(await lock.kind(), isNull);
    });

    test('the real work factor runs off the UI thread', () async {
      final lock = AppLock(
        core: FakeCore(onboarded: true),
        credentials: MemoryCredentialStore(),
        system: FakeSystem(),
        iterations: 10000,
      );
      await lock.enablePin('97531');
      expect(await lock.checkPin('97531'), isTrue);
    });

    test('local_auth: Linux has none; elsewhere, what it says', () async {
      final platform = FakeLocalAuth();
      LocalAuthPlatform.instance = platform;
      expect(await LocalAuthSystem(linux: true).available(), isFalse);
      final system = LocalAuthSystem(auth: LocalAuthentication(), linux: false);
      expect(await system.available(), isTrue);
      platform.supported = false;
      expect(await system.available(), isFalse);
      platform.supported = const LocalAuthException(
        code: LocalAuthExceptionCode.noBiometricHardware,
      );
      expect(await system.available(), isFalse);
      expect(await system.authenticate('Unlock Micnote'), isTrue);
      expect(platform.reason, 'Unlock Micnote');
      platform.result = false;
      expect(await system.authenticate('x'), isFalse);
      platform.result = const LocalAuthException(
        code: LocalAuthExceptionCode.userCanceled,
      );
      expect(await system.authenticate('x'), isFalse);
      expect(LocalAuthSystem(), isA<SystemAuth>());
    });
  });

  group('screens', () {
    setUp(() {
      final view =
          TestWidgetsFlutterBinding.instance.platformDispatcher.views.first;
      view.physicalSize = const Size(1400, 900);
      view.devicePixelRatio = 1;
    });

    Widget locked(FakeCore core, FakeSystem system, CredentialStore store) =>
        app(
          core,
          overrides: [
            systemAuthProvider.overrideWithValue(system),
            credentialStoreProvider.overrideWithValue(store),
          ],
        );

    testWidgets('a PIN lock: the lock screen, a wrong PIN, then in', (
      tester,
    ) async {
      final core = FakeCore(onboarded: true);
      final store = MemoryCredentialStore();
      await AppLock(
        core: core,
        credentials: store,
        system: FakeSystem(),
        iterations: 10,
      ).enablePin('2468');
      await tester.pumpWidget(locked(core, FakeSystem(), store));
      await tester.pumpAndSettle();
      expect(find.text('Micnote is locked'), findsOneWidget);
      // Cancelled: still locked.
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Micnote is locked'), findsOneWidget);

      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '1111');
      await tester.tap(_dialogUnlock);
      await tester.pumpAndSettle();
      expect(find.text('Wrong PIN.'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '2468');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('Micnote is locked'), findsNothing);
      expect(find.text('Micnote'), findsOneWidget);
    });

    testWidgets('five wrong PINs: it says how long to wait', (tester) async {
      final core = FakeCore(onboarded: true);
      final store = MemoryCredentialStore();
      await AppLock(
        core: core,
        credentials: store,
        system: FakeSystem(),
        iterations: 10,
      ).enablePin('2468');
      await tester.pumpWidget(locked(core, FakeSystem(), store));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      for (var i = 0; i < 5; i++) {
        await tester.enterText(find.byType(TextField), '0000');
        await tester.tap(_dialogUnlock);
        await tester.pumpAndSettle();
      }
      expect(find.textContaining('Try again in'), findsOneWidget);
    });

    testWidgets('a system lock: its prompt, refused, then accepted', (
      tester,
    ) async {
      final core = FakeCore(onboarded: true)..settings['app.lock'] = 'system';
      final system = FakeSystem()..says = false;
      await tester.pumpWidget(locked(core, system, MemoryCredentialStore()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Micnote is locked'), findsOneWidget);
      system.says = true;
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(system.asked, ['Unlock Micnote', 'Unlock Micnote']);
      expect(find.text('Micnote is locked'), findsNothing);
    });

    testWidgets('Settings: on with a PIN where there is no system prompt', (
      tester,
    ) async {
      final core = FakeCore(onboarded: true);
      final system = FakeSystem()..there = false;
      final store = MemoryCredentialStore();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            systemAuthProvider.overrideWithValue(system),
            credentialStoreProvider.overrideWithValue(store),
            // The real work factor runs on an isolate, which a widget
            // test's fake clock never lets finish.
            appLockProvider.overrideWith(
              (ref) async => AppLock(
                core: core,
                credentials: store,
                system: system,
                iterations: 10,
              ),
            ),
          ],
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Lock Micnote'), 200);
      expect(find.textContaining('Off.'), findsOneWidget);
      Future<void> turnOn(String pin, String again) async {
        await tester.tap(find.text('Lock Micnote'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).at(0), pin);
        await tester.enterText(find.byType(TextField).at(1), again);
        await tester.tap(find.text('Turn on'));
        await tester.pumpAndSettle();
      }

      await turnOn('12', '12');
      expect(find.text('At least 4 digits, please.'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), '1234');
      await tester.enterText(find.byType(TextField).at(1), '1235');
      await tester.tap(find.text('Turn on'));
      await tester.pumpAndSettle();
      expect(find.text("The two don't match."), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(core.settings['app.lock'], isNull);

      await turnOn('1234', '1234');
      expect(core.settings['app.lock'], 'pin');
      expect(find.textContaining('your Micnote PIN'), findsOneWidget);

      // Off: the PIN first; cancelled leaves it on.
      await tester.tap(find.text('Lock Micnote'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(core.settings['app.lock'], 'pin');
      await tester.tap(find.text('Lock Micnote'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '1234');
      await tester.tap(_dialogUnlock);
      await tester.pumpAndSettle();
      expect(core.settings['app.lock'], isNull);
      expect(await store.read(AppLock.pinKey), isNull);
    });

    testWidgets('Settings: on with the system prompt, if it works', (
      tester,
    ) async {
      final core = FakeCore(onboarded: true);
      final system = FakeSystem()..says = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            coreProvider.overrideWith((ref) async => core),
            systemAuthProvider.overrideWithValue(system),
            credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
          ],
          child: const MaterialApp(home: SettingsPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Lock Micnote'), 200);
      await tester.tap(find.text('Lock Micnote'));
      await tester.pumpAndSettle();
      expect(core.settings['app.lock'], isNull, reason: 'the prompt failed');
      system.says = true;
      await tester.tap(find.text('Lock Micnote'));
      await tester.pumpAndSettle();
      expect(core.settings['app.lock'], 'system');
      expect(find.textContaining('fingerprint, face'), findsOneWidget);
    });
  });

  testWidgets('the PIN dialog closed while it checks: nothing more', (
    tester,
  ) async {
    final lock = _SlowLock(FakeCore(onboarded: true));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<bool>(
              context: context,
              builder: (_) => PinDialog(lock: lock, reason: 'Unlock'),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '1234');
    await tester.tap(_dialogUnlock);
    await tester.pump();
    // Checking: the button waits.
    expect(tester.widget<FilledButton>(_dialogUnlock).onPressed, isNull);
    Navigator.of(tester.element(find.byType(PinDialog))).pop();
    await tester.pumpAndSettle();
    lock.answer.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(PinDialog), findsNothing);
  });

  testWidgets('without the app lock, tools go ahead', (tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      Builder(
        builder: (c) {
          context = c;
          return const SizedBox();
        },
      ),
    );
    final moves = ActionMoves(FakeCore(onboarded: true));
    final registry = ConnectorRegistry(const []);
    final tools = ActionTools(moves, ActionRunner(moves, registry), registry);
    expect(await tools.unlock(context, 'x'), isTrue);
  });

  // Not const, as widget_test.dart's app: the router and Settings build these
  // as compile-time constants, so with the suite compiled together their
  // constructors only sometimes counted as run (coverage).
  test('the lock screen and its switch, built at run time', () {
    expect(LockPage(key: UniqueKey()).key, isA<UniqueKey>());
    expect(AppLockTile(key: UniqueKey()).key, isA<UniqueKey>());
  });
}

class _SlowLock extends AppLock {
  _SlowLock(FakeCore core)
    : super(
        core: core,
        credentials: MemoryCredentialStore(),
        system: FakeSystem(),
        iterations: 10,
      );

  final answer = Completer<bool>();

  @override
  Future<bool> checkPin(String pin) => answer.future;
}

/// The PIN dialog's Unlock (the lock screen has one too).
final _dialogUnlock = find.descendant(
  of: find.byType(AlertDialog),
  matching: find.widgetWithText(FilledButton, 'Unlock'),
);

List<int> _hex(String s) => [
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
];
