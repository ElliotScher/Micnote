// The no-external-launch guarantee (stage 4 §4.10): the app does every task
// itself and never hands it to a browser, a mail app, `mailto:` or another
// program. This fails if any of the app's code, or any plugin it bundles,
// could.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// What would hand work to something else.
final _forbidden = <String, RegExp>{
  'url_launcher': RegExp(r'url_launcher'),
  'launchUrl': RegExp(r'\blaunch(Url|UrlString)?\s*\('),
  'mailto:': RegExp(r'mailto:'),
  'tel: / sms:': RegExp(r'''['"](tel|sms):'''),
  'xdg-open / open / start': RegExp(
    r'''Process\.(run|start)\w*\(\s*['"](xdg-open|open|start|explorer|cmd)['"]''',
  ),
  'android intents': RegExp(r'android_intent|AndroidIntent'),
};

/// The one exception: opening the browser to sign in when an account is
/// connected (stage 4 §4.8). Only https, and only this file.
const _signIn = 'lib/connectors/browser_signin.dart';

void main() {
  test('no code in the app hands a task to another program', () {
    final hits = <String>[];
    final roots = [Directory('lib'), Directory('packages/micnote_core/lib')];
    for (final root in roots) {
      for (final f in root.listSync(recursive: true).whereType<File>()) {
        if (!f.path.endsWith('.dart') || f.path == _signIn) continue;
        final text = f.readAsStringSync();
        for (final MapEntry(:key, :value) in _forbidden.entries) {
          if (value.hasMatch(text)) hits.add('${f.path}: $key');
        }
      }
    }
    expect(hits, isEmpty);
  });

  test('only the sign-in file uses the launcher, and only for https', () {
    final users = [
      for (final f in Directory('lib').listSync(recursive: true))
        if (f is File &&
            f.path.endsWith('.dart') &&
            f.readAsStringSync().contains('package:url_launcher'))
          f.path,
    ];
    expect(users, [_signIn]);
    final text = File(_signIn).readAsStringSync();
    expect(text, contains("url.scheme != 'https'"));
    expect(
      RegExp(r'launchUrl\(').allMatches(text).length,
      1,
      reason: 'one call, after the https check',
    );
  });

  test('no other launching plugin is a dependency', () {
    final lock = File('pubspec.lock').readAsStringSync();
    for (final name in ['android_intent_plus', 'open_filex', 'open_file']) {
      expect(lock.contains('\n  $name:'), isFalse, reason: name);
    }
  });

  test('the check itself finds what it looks for', () {
    for (final sample in [
      "import 'package:url_launcher/url_launcher.dart';",
      'await launchUrl(uri);',
      "final u = 'mailto:jeff@example.com';",
      "Process.run('xdg-open', [url]);",
    ]) {
      expect(
        _forbidden.values.any((r) => r.hasMatch(sample)),
        isTrue,
        reason: sample,
      );
    }
  });
}
