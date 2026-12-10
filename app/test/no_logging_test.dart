// No content in logs (stage 7 §4.5): what was said, a draft, an email or a
// token must never end up in a log file or a terminal, where other programs
// and crash reporters can read it. Neither the app nor the core logs at all,
// so the check is that nothing starts to: no print, no stderr, no logger,
// and the speech and language libraries stay silenced. The CLI (core/cli)
// prints by design, to its user's own terminal, and isn't checked.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Printing or logging, in the app's Dart.
final _dart = <String, RegExp>{
  'print / debugPrint': RegExp(r'\b(print|debugPrint)\s*\('),
  'stdout / stderr': RegExp(r'\b(stdout|stderr)\.'),
  'dart:developer log': RegExp(r'''\bdeveloper\.log\b|\blog\s*\(\s*['"]'''),
  'a logger': RegExp(r'package:logging|\bLogger\('),
};

/// The same, in the core library's C++.
final _cpp = <String, RegExp>{
  'iostream': RegExp(r'std::(cout|cerr|clog)'),
  'stdio': RegExp(r'\b(f?printf|puts|fputs|perror)\s*\('),
};

/// Runs at build time and shows CMake's output; never part of the app.
const _buildHook = 'packages/micnote_core/lib/src/build_hook.dart';

List<String> _hits(
  List<String> roots,
  String ext,
  Map<String, RegExp> rules,
) => [
  for (final root in roots)
    for (final f in Directory(root).listSync(recursive: true).whereType<File>())
      if (f.path.endsWith(ext) && f.path != _buildHook)
        for (final MapEntry(:key, :value) in rules.entries)
          if (value.hasMatch(f.readAsStringSync())) '${f.path}: $key',
];

void main() {
  test('the app never prints or logs', () {
    expect(
      _hits(['lib', 'packages/micnote_core/lib'], '.dart', _dart),
      isEmpty,
    );
  });

  test('the core library never prints or logs', () {
    final roots = ['../core/src', '../core/include'];
    expect(_hits(roots, '.cpp', _cpp), isEmpty);
    expect(_hits(roots, '.hpp', _cpp), isEmpty);
    expect(_hits(roots, '.h', _cpp), isEmpty);
  });

  test('whisper.cpp and llama.cpp stay silent', () {
    final asr = File('../core/src/asr/whisper_engine.cpp').readAsStringSync();
    expect(asr, contains('whisper_log_set(Quiet'));
    expect(asr, contains('ggml_log_set(Quiet'));
    // Off, so a transcript is never printed as it's made.
    for (final flag in [
      'print_progress',
      'print_realtime',
      'print_timestamps',
      'print_special',
    ]) {
      expect(asr, contains('p.$flag = false;'), reason: flag);
    }
    final llm = File('../core/src/planner/llm/llama_backend.cpp')
        .readAsStringSync();
    expect(llm, contains('llama_log_set(Quiet'));
  });

  test('the check itself finds what it looks for', () {
    for (final sample in [
      "print('transcript: \$text');",
      'debugPrint(draft.toString());',
      'stderr.writeln(token);',
      "developer.log('x');",
      "import 'package:logging/logging.dart';",
    ]) {
      expect(
        _dart.values.any((r) => r.hasMatch(sample)),
        isTrue,
        reason: sample,
      );
    }
    for (final sample in [
      'std::cerr << text;',
      'fprintf(stderr, "%s", text);',
      'printf("%s\\n", text);',
    ]) {
      expect(
        _cpp.values.any((r) => r.hasMatch(sample)),
        isTrue,
        reason: sample,
      );
    }
    // Formatting into a buffer isn't logging.
    expect(
      _cpp.values.any((r) => r.hasMatch('snprintf(buf, n, "%d", x);')),
      isFalse,
    );
  });
}
