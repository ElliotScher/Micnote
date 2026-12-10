// Navigation (go_router). Where you land depends on the core: a start
// screen while it opens (or if it can't), the first-run screens until
// they're done, the lock screen while the app lock is on and Micnote hasn't
// been unlocked, then the inbox.
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'actions/actions_page.dart';
import 'features/devices/devices_page.dart';
import 'features/onboarding/onboarding_page.dart';
import 'features/settings/settings_page.dart';
import 'features/shell/home_shell.dart';
import 'features/shell/start_page.dart';
import 'security/lock_ui.dart';
import 'state/providers.dart';

abstract final class Routes {
  static const start = '/start';
  static const onboarding = '/onboarding';
  static const home = '/';
  static const settings = '/settings';
  static const devices = '/devices';
  static const actions = '/actions';
  static const locked = '/locked';
}

final routerProvider = Provider<GoRouter>((ref) {
  // Re-runs the redirect whenever the first-run state changes.
  final refresh = ValueNotifier(0);
  ref.listen(onboardedProvider, (_, _) => refresh.value++);
  ref.listen(lockKindProvider, (_, _) => refresh.value++);
  ref.listen(unlockedProvider, (_, _) => refresh.value++);
  ref.onDispose(refresh.dispose);

  final router = GoRouter(
    initialLocation: Routes.start,
    refreshListenable: refresh,
    redirect: (context, state) {
      final here = state.matchedLocation;
      final onboarded = ref.read(onboardedProvider);
      if (!onboarded.hasValue) {
        return here == Routes.start ? null : Routes.start;
      }
      if (onboarded.value == false) {
        return here == Routes.onboarding ? null : Routes.onboarding;
      }
      // Nothing shows until it's known whether the lock is on.
      final lock = ref.read(lockKindProvider);
      if (!lock.hasValue && !lock.hasError) {
        return here == Routes.start ? null : Routes.start;
      }
      if (lock.value != null && !ref.read(unlockedProvider)) {
        return here == Routes.locked ? null : Routes.locked;
      }
      return here == Routes.start ||
              here == Routes.onboarding ||
              here == Routes.locked
          ? Routes.home
          : null;
    },
    routes: [
      GoRoute(path: Routes.start, builder: (_, _) => const StartPage()),
      GoRoute(
        path: Routes.onboarding,
        builder: (_, _) => const OnboardingPage(),
      ),
      GoRoute(path: Routes.home, builder: (_, _) => const HomeShell()),
      GoRoute(path: Routes.settings, builder: (_, _) => const SettingsPage()),
      GoRoute(path: Routes.devices, builder: (_, _) => const DevicesPage()),
      GoRoute(path: Routes.actions, builder: (_, _) => const ActionsPage()),
      GoRoute(path: Routes.locked, builder: (_, _) => const LockPage()),
    ],
  );
  ref.onDispose(router.dispose);
  return router;
});
