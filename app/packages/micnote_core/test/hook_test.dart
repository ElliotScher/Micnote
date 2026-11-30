// The build hook (lib/src/build_hook.dart) for every target it knows, through the
// hooks package's own test harness. CMake is replaced by a recorder, so the
// commands for Android, Apple and Windows are checked on any computer; the
// real build for this one is what every other test here runs against.
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:test/test.dart';

import 'package:micnote_core/src/build_hook.dart' as hook;

/// Each command the hook ran, and the batch file when there is one.
final commands = <List<String>>[];
String? batch;
var builds = true; // whether the fake CMake leaves a library behind

Future<void> fakeCmake(String exe, List<String> args, File log) async {
  commands.add([exe, ...args]);
  final Directory build;
  if (exe == 'cmd') {
    final script = File(args.last);
    batch = script.readAsStringSync();
    build = script.parent;
  } else if (args.first == '--build') {
    build = Directory(args[1]);
  } else {
    return; // configuring
  }
  if (!builds) return;
  for (final name in ['libmicnote.so', 'libmicnote.dylib', 'micnote.dll']) {
    File('${build.path}/bin/$name').createSync(recursive: true);
  }
}

/// Stand-in tools: the harness checks the files it's given exist.
late Directory tools;

/// [relative] under [tools], made to exist, as a compiler with a linker and
/// an archiver beside it.
CCompilerConfig compiler(String relative, {WindowsCCompilerConfig? windows}) {
  File tool(String p) => File('${tools.path}/$p')..createSync(recursive: true);
  final c = tool(relative);
  return CCompilerConfig(
    compiler: c.uri,
    linker: tool('ld').uri,
    archiver: tool('ar').uri,
    windows: windows,
  );
}

/// Runs the hook for a target; returns the configure command's arguments.
Future<List<String>> configureFor({
  required OS os,
  required Architecture arch,
  CCompilerConfig? cc,
  LinkModePreference link = LinkModePreference.dynamic,
}) async {
  commands.clear();
  CodeAsset? asset;
  await testCodeBuildHook(
    mainMethod: hook.main,
    targetOS: os,
    targetArchitecture: arch,
    cCompiler: cc,
    linkModePreference: link,
    targetAndroidNdkApi: 26,
    macOSDeploymentVersion: AppleVersion(13, minor: 3),
    iOSDeploymentVersion: AppleVersion(16),
    check: (input, output) {
      asset = output.assets.code.single;
      expect(output.dependencies, isNotEmpty, reason: 'rebuilt on change');
    },
  );
  expect(asset!.file!.path, endsWith(os.dylibFileName('micnote')));
  final configure = commands.firstWhere(
    (c) => c.contains('-S'),
    orElse: () => commands.first,
  );
  return configure;
}

void main() {
  setUpAll(() => tools = Directory.systemTemp.createTempSync('micnote_tools'));
  tearDownAll(() => tools.deleteSync(recursive: true));
  setUp(() {
    hook.runProcess = fakeCmake;
    builds = true;
    batch = null;
  });
  tearDown(() => hook.runProcess = hook.run);

  test('Linux: this machine, with the C++ compiler beside the C one', () async {
    var args = await configureFor(
      os: OS.linux,
      arch: Architecture.current,
      cc: compiler('bin/clang'),
    );
    expect(args, contains('-DCMAKE_CXX_COMPILER=${tools.path}/bin/clang++'));
    expect(args, contains('-DMICNOTE_SHARED=ON'));
    expect(commands.last, contains('--build'));
    args = await configureFor(
      os: OS.linux,
      arch: Architecture.current,
      cc: compiler('bin/gcc'),
    );
    expect(args, contains('-DCMAKE_CXX_COMPILER=${tools.path}/bin/g++'));
    args = await configureFor(os: OS.linux, arch: Architecture.current);
    expect(args.where((a) => a.contains('COMPILER')), isEmpty);
  });

  test('Linux: no cross-builds', () async {
    final other = Architecture.current == Architecture.x64
        ? Architecture.arm64
        : Architecture.x64;
    await expectLater(
      configureFor(os: OS.linux, arch: other),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('Android: the NDK toolchain file, the ABI, the API level', () async {
    final cc = compiler('ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/clang');
    final ndk = '${tools.path}/ndk';
    for (final (arch, abi) in [
      (Architecture.arm64, 'arm64-v8a'),
      (Architecture.arm, 'armeabi-v7a'),
      (Architecture.x64, 'x86_64'),
      (Architecture.ia32, 'x86'),
    ]) {
      final args = await configureFor(os: OS.android, arch: arch, cc: cc);
      expect(args, contains('-DANDROID_ABI=$abi'));
      expect(
        args,
        contains(
          '-DCMAKE_TOOLCHAIN_FILE=$ndk/build/cmake/android.toolchain.cmake',
        ),
      );
      expect(args, contains('-DANDROID_PLATFORM=android-26'));
      expect(args, contains('-DANDROID_STL=c++_static'));
    }
    await expectLater(
      configureFor(os: OS.android, arch: Architecture.riscv64, cc: cc),
      throwsA(isA<UnsupportedError>()),
    );
    await expectLater(
      configureFor(os: OS.android, arch: Architecture.arm64),
      throwsA(isA<StateError>()),
      reason: 'no NDK compiler given',
    );
  });

  test('macOS and iOS: the architecture and the deployment target', () async {
    var args = await configureFor(os: OS.macOS, arch: Architecture.arm64);
    expect(args, contains('-DCMAKE_OSX_ARCHITECTURES=arm64'));
    expect(args, contains('-DCMAKE_OSX_DEPLOYMENT_TARGET=13.3'));
    args = await configureFor(os: OS.macOS, arch: Architecture.x64);
    expect(args, contains('-DCMAKE_OSX_ARCHITECTURES=x86_64'));
    args = await configureFor(os: OS.iOS, arch: Architecture.arm64);
    expect(args, contains('-DCMAKE_SYSTEM_NAME=iOS'));
    expect(args, contains('-DCMAKE_OSX_SYSROOT=iphoneos'));
    expect(args, contains('-DCMAKE_OSX_DEPLOYMENT_TARGET=16.0'));
    await expectLater(
      configureFor(os: OS.macOS, arch: Architecture.riscv64),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('Windows: one batch file, inside the developer prompt', () async {
    await configureFor(
      os: OS.windows,
      arch: Architecture.x64,
      cc: compiler(
        'vs/cl.exe',
        windows: WindowsCCompilerConfig(
          developerCommandPrompt: DeveloperCommandPrompt(
            script: compiler('vs/VsDevCmd.bat').compiler,
            arguments: ['-arch=x64'],
          ),
        ),
      ),
    );
    expect(commands.single.take(3), ['cmd', '/d', '/c']);
    final lines = batch!.split('\r\n');
    expect(lines.first, '@echo off');
    expect(lines[1], startsWith('call '));
    expect(lines[1], endsWith(' "-arch=x64" || exit /b 1'));
    expect(lines[2], contains('-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded'));
    expect(lines[3], contains('--target micnote'));
    await expectLater(
      configureFor(
        os: OS.windows,
        arch: Architecture.x64,
        cc: compiler('vs/cl.exe', windows: WindowsCCompilerConfig()),
      ),
      throwsA(isA<StateError>()),
      reason: 'no developer prompt',
    );
  });

  test('a batch file word: quoted when it must be, % doubled', () {
    expect(hook.batQuote('plain'), 'plain');
    expect(hook.batQuote(r'C:\Program Files\x'), r'"C:\Program Files\x"');
    expect(hook.batQuote('-DX=1'), '"-DX=1"');
    expect(hook.batQuote('50%'), '50%%');
  });

  test('refused: other systems, static linking, no library built', () async {
    await expectLater(
      configureFor(os: OS.fuchsia, arch: Architecture.x64),
      throwsA(isA<UnsupportedError>()),
    );
    await expectLater(
      configureFor(
        os: OS.linux,
        arch: Architecture.current,
        link: LinkModePreference.static,
      ),
      throwsA(isA<UnsupportedError>()),
    );
    builds = false;
    await expectLater(
      configureFor(os: OS.linux, arch: Architecture.current),
      throwsA(isA<StateError>()),
    );
  });

  test('a build without code assets does nothing', () async {
    commands.clear();
    await testBuildHook(
      mainMethod: hook.main,
      extensions: const [],
      check: (input, output) => expect(output.assets.encodedAssets, isEmpty),
    );
    expect(commands, isEmpty);
  });

  test('running a program: its output logged; a failure thrown', () async {
    final dir = Directory.systemTemp.createTempSync('micnote_hook');
    addTearDown(() => dir.deleteSync(recursive: true));
    final log = File('${dir.path}/hook.log')..writeAsStringSync('');
    final dart = Platform.resolvedExecutable;
    await hook.run(dart, ['--version'], log);
    expect(log.readAsStringSync(), contains('Dart SDK version'));
    await expectLater(
      hook.run(dart, ['--no-such-flag'], log),
      throwsA(isA<ProcessException>()),
    );
    expect(log.readAsStringSync(), contains('--no-such-flag'));
  });
}
