// The one place the app opens another program: the system browser, once,
// to sign in when an account is connected (stage 4 §4.8). Google refuses
// sign-in inside an embedded web view, so OAuth's loopback flow is the
// compliant way. Actions themselves never leave the app; the guard in
// test/no_external_launch_test.dart allows this file and nothing else.
import 'package:url_launcher/url_launcher.dart';

Future<void> openSignInPage(Uri url) async {
  if (url.scheme != 'https') {
    throw ArgumentError('sign-in pages are https: $url');
  }
  if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
    throw StateError("Couldn't open the browser to sign in.");
  }
}
