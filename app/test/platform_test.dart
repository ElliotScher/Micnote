// The thin layers over platform plugins: secure storage for the core's
// secrets and the connectors' tokens, the file dialog for attachments, and
// the browser opened to sign in.
// Each plugin is replaced by its own test double, so what is checked is
// what the app asks of it.
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:micnote/connectors/browser_signin.dart';
import 'package:micnote/connectors/credentials.dart';
import 'package:micnote/connectors/email/email_connector.dart';
import 'package:micnote/core/secure_secret_store.dart';
import 'package:micnote/features/settings/model_downloads.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

class FakeLauncher extends Fake
    with MockPlatformInterfaceMixin
    implements UrlLauncherPlatform {
  final opened = <String>[];
  bool works = true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    expect(options.mode, PreferredLaunchMode.externalApplication);
    opened.add(url);
    return works;
  }
}

class FakeFileSelector extends Fake
    with MockPlatformInterfaceMixin
    implements FileSelectorPlatform {
  List<XFile> picked = [];
  XFile? pickedOne;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => pickedOne;

  @override
  Future<List<XFile>> openFiles({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => picked;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('attaching opens the system file dialog: the paths picked', () async {
    final selector = FakeFileSelector()
      ..picked = [XFile('/home/me/q3.pdf'), XFile('/home/me/notes.txt')];
    FileSelectorPlatform.instance = selector;
    expect(await pickWithDialog(), ['/home/me/q3.pdf', '/home/me/notes.txt']);
    selector.picked = [];
    expect(await pickWithDialog(), isEmpty, reason: 'cancelled');
  });

  test('a model file the user has: the system dialog, one file', () async {
    final selector = FakeFileSelector()..pickedOne = XFile('/home/me/q.gguf');
    FileSelectorPlatform.instance = selector;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final pick = container.read(modelFilePickerProvider);
    expect(await pick(), '/home/me/q.gguf');
    selector.pickedOne = null;
    expect(await pick(), isNull, reason: 'cancelled');
  });

  test('the core\'s secrets: only the app\'s own entries, base64', () async {
    FlutterSecureStorage.setMockInitialValues({
      'micnote.core/db_key': base64Encode([1, 2, 3]),
      'someone.else/key': 'x',
    });
    final store = SecureSecretStore();
    expect(await store.loadAll(), {
      'db_key': Uint8List.fromList([1, 2, 3]),
    });
    await store.save('link/aa', Uint8List.fromList([9]));
    expect((await store.loadAll())['link/aa'], [9]);
    await store.save('link/aa', null);
    expect((await store.loadAll()).containsKey('link/aa'), isFalse);
    expect(
      await const FlutterSecureStorage().read(key: 'someone.else/key'),
      'x',
      reason: 'never touched',
    );
  });

  test('connector credentials: read, write, delete', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureCredentialStore();
    final key = credentialKey('email', 'me@example.org');
    expect(key, 'conn/email/me@example.org');
    expect(await store.read(key), isNull);
    await store.write(key, 'token');
    expect(await store.read(key), 'token');
    await store.delete(key);
    expect(await store.read(key), isNull);
  });

  group('the sign-in page', () {
    late FakeLauncher launcher;

    setUp(() => UrlLauncherPlatform.instance = launcher = FakeLauncher());

    test('opens in the browser', () async {
      await openSignInPage(Uri.parse('https://accounts.example/auth?x=1'));
      expect(launcher.opened, ['https://accounts.example/auth?x=1']);
    });

    test('only https', () async {
      await expectLater(
        openSignInPage(Uri.parse('http://accounts.example/auth')),
        throwsArgumentError,
      );
      expect(launcher.opened, isEmpty);
    });

    test('says so when no browser opens', () async {
      launcher.works = false;
      await expectLater(
        openSignInPage(Uri.parse('https://accounts.example/auth')),
        throwsA(isA<StateError>()),
      );
    });
  });
}
