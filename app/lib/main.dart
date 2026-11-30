import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'features/inbox/player.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  initPlayback(); // media_kit (libmpv); the app runs without it
  runApp(const ProviderScope(child: MicnoteApp()));
}
