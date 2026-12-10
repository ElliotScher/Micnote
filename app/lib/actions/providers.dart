// The action framework's providers: the connectors this app has, and the
// tools to move and run actions once the core is open.
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connectors/providers.dart';
import '../security/lock_ui.dart';
import '../state/providers.dart';
import 'action.dart';
import 'connector.dart';
import 'registry.dart';
import 'runner.dart';

/// The connectors: email, GitHub, calendar and tasks.
final connectorsProvider = FutureProvider<List<Connector>>(
  (ref) async => [
    await ref.watch(emailConnectorProvider.future),
    await ref.watch(githubConnectorProvider.future),
    await ref.watch(calendarConnectorProvider.future),
    await ref.watch(tasksConnectorProvider.future),
  ],
);

/// The registry, attached to the core: registered, and answering lookups.
final connectorRegistryProvider = FutureProvider<ConnectorRegistry>((
  ref,
) async {
  final registry = ConnectorRegistry(
    await ref.watch(connectorsProvider.future),
  );
  final core = await ref.watch(coreProvider.future);
  await registry.attach(core);
  ref.onDispose(registry.detach);
  return registry;
});

class ActionTools {
  const ActionTools(
    this.moves,
    this.runner,
    this.registry, {
    this.unlock = _noLock,
  });

  final ActionMoves moves;
  final ActionRunner runner;
  final ConnectorRegistry registry;

  /// Asks to unlock before a high-risk action is confirmed, if the app lock
  /// is on (security/app_lock.dart); true to go ahead.
  final Future<bool> Function(BuildContext context, String reason) unlock;

  static Future<bool> _noLock(BuildContext context, String reason) async =>
      true;
}

final actionToolsProvider = FutureProvider<ActionTools>((ref) async {
  final core = await ref.watch(coreProvider.future);
  final registry = await ref.watch(connectorRegistryProvider.future);
  final moves = ActionMoves(core);
  final lock = await ref.watch(appLockProvider.future);
  return ActionTools(
    moves,
    ActionRunner(moves, registry),
    registry,
    unlock: (context, reason) => unlockApp(context, lock, reason),
  );
});
