// Where a puck plugged in by USB is likely to be. The puck is a USB serial
// device: /dev/ttyACM0 on Linux, /dev/cu.usbmodem… on macOS, COM3 and so on
// on Windows (which has no directory to look in, so it's typed).
import 'dart:io';

/// The likely ports, sorted. [os] (Platform.operatingSystem's names) and
/// [dev] are this computer's unless a test gives others.
List<String> likelyUsbPorts({String? os, String dev = '/dev'}) {
  final prefixes = switch (os ?? Platform.operatingSystem) {
    'macos' => const ['cu.usbmodem'],
    'linux' => const ['ttyACM', 'ttyUSB'],
    _ => const <String>[],
  };
  if (prefixes.isEmpty) return const [];
  try {
    return Directory(dev)
        .listSync(followLinks: false)
        .map((e) => e.path)
        .where((p) => prefixes.any((x) => p.split('/').last.startsWith(x)))
        .toList()
      ..sort();
  } on FileSystemException {
    return const [];
  }
}
