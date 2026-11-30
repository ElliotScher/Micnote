// The build hook's entry point, run by Dart's and Flutter's hook runner:
// what it does is lib/src/build_hook.dart, which test/hook_test.dart covers.
// coverage:ignore-file
import 'package:micnote_core/src/build_hook.dart' as micnote;

void main(List<String> args) => micnote.main(args);
