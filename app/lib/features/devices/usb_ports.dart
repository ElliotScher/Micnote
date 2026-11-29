// Where a puck plugged in by USB is likely to be. The puck is a USB serial
// device: /dev/ttyACM0 on Linux, /dev/cu.usbmodem… on macOS, COM3 and so on
// on Windows (which has no directory to look in, so it's typed).
import 'dart:io';

List<String> likelyUsbPorts() {
  final (dir, prefixes) = Platform.isMacOS
      ? ('/dev', ['cu.usbmodem'])
      : Platform.isLinux
      ? ('/dev', ['ttyACM', 'ttyUSB'])
      : ('', <String>[]);
  if (dir.isEmpty) return const [];
  try {
    return Directory(dir)
        .listSync(followLinks: false)
        .map((e) => e.path)
        .where((p) => prefixes.any((x) => p.split('/').last.startsWith(x)))
        .toList()
      ..sort();
  } on FileSystemException {
    return const [];
  }
}
