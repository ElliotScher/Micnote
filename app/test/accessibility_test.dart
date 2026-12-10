// The accessibility pass (stage 4 PR 7): every main screen, in light and
// dark, against Flutter's guidelines: text contrast (WCAG AA), tap targets a
// screen reader can name, and tap targets big enough to hit (48 px on
// Android, 44 on iOS). Keyboard use is tested with the confirm sheet in
// actions_test.dart.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' show FakeCore, app;

Future<void> meetsAll(WidgetTester tester) async {
  await expectLater(tester, meetsGuideline(textContrastGuideline));
  await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
  await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
  await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
}

void main() {
  for (final brightness in Brightness.values) {
    group('${brightness.name}:', () {
      setUp(() {
        final binding = TestWidgetsFlutterBinding.instance;
        final view = binding.platformDispatcher.views.first;
        view.physicalSize = const Size(1400, 900);
        view.devicePixelRatio = 1;
        binding.platformDispatcher.platformBrightnessTestValue = brightness;
      });
      tearDown(
        () => TestWidgetsFlutterBinding.instance.platformDispatcher
            .clearPlatformBrightnessTestValue(),
      );

      testWidgets('first run', (tester) async {
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(app(FakeCore()));
        await tester.pumpAndSettle();
        for (var step = 0; step < 3; step++) {
          await meetsAll(tester);
          if (step < 2) {
            await tester.tap(find.text('Next'));
            await tester.pumpAndSettle();
          }
        }
        handle.dispose();
      });

      testWidgets('the inbox, with a recording open', (tester) async {
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(app(FakeCore(onboarded: true)));
        await tester.pumpAndSettle();
        await meetsAll(tester);
        await tester.tap(find.byIcon(Icons.graphic_eq));
        await tester.pumpAndSettle();
        await meetsAll(tester);
        handle.dispose();
      });

      testWidgets('actions, pucks and settings', (tester) async {
        final handle = tester.ensureSemantics();
        final core = FakeCore(onboarded: true)
          ..devices = [
            {
              'name': 'Desk puck',
              'device_id': '0011223344556677',
              'fw_version': '0.1.0',
              'last_seen': 1790000000000,
            },
          ];
        await tester.pumpWidget(app(core));
        await tester.pumpAndSettle();
        for (final page in ['Actions', 'Pucks', 'Settings']) {
          await tester.tap(find.byTooltip(page));
          await tester.pumpAndSettle();
          await meetsAll(tester);
          if (page == 'Actions') {
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await meetsAll(tester);
          }
          await tester.tap(find.byType(BackButton));
          await tester.pumpAndSettle();
        }
        handle.dispose();
      });
    });
  }
}
