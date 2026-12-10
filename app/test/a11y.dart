// Flutter's accessibility guidelines, for any screen under test (stage 4
// PR 7): text contrast (WCAG AA), tap targets a screen reader can name, and
// tap targets big enough to hit (48 px on Android, 44 on iOS).
import 'package:flutter_test/flutter_test.dart';

Future<void> checkAccessibility(WidgetTester tester) async {
  final handle = tester.ensureSemantics();
  await tester.pump();
  await expectLater(tester, meetsGuideline(textContrastGuideline));
  await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
  await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
  await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
  handle.dispose();
}
