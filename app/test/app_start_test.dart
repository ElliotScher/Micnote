// The app as it starts for real: main() with the real core (libmicnote,
// built by micnote_core's build hook), opened in a temporary support folder
// with secure storage in memory. The other tests put a fake core in its
// place; this one checks the real one is wired up.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/main.dart' as app;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class FakePaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  FakePaths(this.support);

  final String support;

  @override
  Future<String?> getApplicationSupportPath() async => support;
}

void main() {
  testWidgets('starts with the real core: a database, its key saved', (
    tester,
  ) async {
    final dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('micnote_start'),
    ))!;
    addTearDown(() => dir.deleteSync(recursive: true));
    PathProviderPlatform.instance = FakePaths(dir.path);
    FlutterSecureStorage.setMockInitialValues({});

    app.main();
    // The core opens on a background isolate: real time, not test time.
    for (var i = 0; i < 100 && find.text('Welcome').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
    }
    expect(find.text('Welcome'), findsOneWidget, reason: 'first run');
    expect(File('${dir.path}/micnote.db').existsSync(), isTrue);
    final saved = await tester.runAsync(
      () => const FlutterSecureStorage().readAll(),
    );
    expect(
      saved!.keys.where((k) => k.startsWith('micnote.core/')),
      isNotEmpty,
      reason: "the database's key, in secure storage",
    );
    // Closed with the app: the core is closed too.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
  });
}
