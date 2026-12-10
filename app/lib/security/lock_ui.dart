// The app lock's screens (app_lock.dart): the lock screen the router shows
// while Micnote is locked, the PIN prompts, and the Settings switch.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connectors/providers.dart';
import '../state/providers.dart';
import 'app_lock.dart';

final systemAuthProvider = Provider<SystemAuth>((ref) => LocalAuthSystem());

final appLockProvider = FutureProvider<AppLock>((ref) async {
  final core = await ref.watch(coreProvider.future);
  final lock = AppLock(
    core: core,
    credentials: ref.watch(credentialStoreProvider),
    system: ref.watch(systemAuthProvider),
  );
  await lock.kind();
  return lock;
});

/// Which lock is on, if any.
final lockKindProvider = FutureProvider<LockKind?>((ref) async {
  final lock = await ref.watch(appLockProvider.future);
  return lock.kind();
});

/// Whether this device has a system prompt the lock can use.
final systemLockAvailableProvider = FutureProvider<bool>(
  (ref) => ref.watch(systemAuthProvider).available(),
);

/// Whether Micnote has been unlocked since it opened.
final unlockedProvider = NotifierProvider<Unlocked, bool>(Unlocked.new);

class Unlocked extends Notifier<bool> {
  @override
  bool build() => false;

  void unlock() => state = true;
}

/// Asks the user to unlock, the way the lock that's on does. True with no
/// lock on.
Future<bool> unlockApp(
  BuildContext context,
  AppLock lock,
  String reason,
) async {
  switch (lock.current) {
    case null:
      return true;
    case LockKind.system:
      return lock.system.authenticate(reason);
    case LockKind.pin:
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => PinDialog(lock: lock, reason: reason),
      );
      return ok ?? false;
  }
}

class LockPage extends ConsumerWidget {
  const LockPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    Future<void> unlock() async {
      // Loaded: the router only shows this once it knows the lock is on.
      final lock = ref.read(appLockProvider).requireValue;
      if (await unlockApp(context, lock, 'Unlock Micnote')) {
        ref.read(unlockedProvider.notifier).unlock();
      }
    }

    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lock_outline,
              size: 48,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(
              'Micnote is locked',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 24),
            FilledButton(onPressed: unlock, child: const Text('Unlock')),
          ],
        ),
      ),
    );
  }
}

/// Asks for the PIN; pops true once it's right, false if cancelled.
class PinDialog extends StatefulWidget {
  const PinDialog({super.key, required this.lock, required this.reason});

  final AppLock lock;
  final String reason;

  @override
  State<PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<PinDialog> {
  final _pin = TextEditingController();
  String? _error;
  bool _checking = false;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    setState(() => _checking = true);
    final ok = await widget.lock.checkPin(_pin.text);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop(true);
      return;
    }
    final wait = widget.lock.wait;
    setState(() {
      _checking = false;
      _pin.clear();
      _error = wait > Duration.zero
          ? 'Wrong PIN. Try again in ${wait.inSeconds} s.'
          : 'Wrong PIN.';
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.reason),
    content: TextField(
      controller: _pin,
      autofocus: true,
      obscureText: true,
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      decoration: InputDecoration(labelText: 'PIN', errorText: _error),
      onSubmitted: (_) => _check(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _checking ? null : _check,
        child: const Text('Unlock'),
      ),
    ],
  );
}

/// Asks for a new PIN, twice; pops it, or null if cancelled.
class SetPinDialog extends StatefulWidget {
  const SetPinDialog({super.key});

  @override
  State<SetPinDialog> createState() => _SetPinDialogState();
}

class _SetPinDialogState extends State<SetPinDialog> {
  final _pin = TextEditingController();
  final _again = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    _again.dispose();
    super.dispose();
  }

  void _save() {
    if (!AppLock.validPin(_pin.text)) {
      setState(
        () => _error = 'At least ${AppLock.minPinLength} digits, please.',
      );
    } else if (_pin.text != _again.text) {
      setState(() => _error = "The two don't match.");
    } else {
      Navigator.of(context).pop(_pin.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    TextField field(TextEditingController c, String label, {String? error}) =>
        TextField(
          controller: c,
          obscureText: true,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(labelText: label, errorText: error),
        );
    return AlertDialog(
      title: const Text('Choose a PIN for Micnote'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            "This computer has no fingerprint or face prompt Micnote can "
            "use, so the lock asks for a PIN of its own. If you forget it, "
            "you'll need to set Micnote up again.",
          ),
          const SizedBox(height: 12),
          field(_pin, 'PIN'),
          field(_again, 'The same PIN again', error: _error),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _save, child: const Text('Turn on')),
      ],
    );
  }
}

/// Settings › Privacy: the lock's switch.
class AppLockTile extends ConsumerWidget {
  const AppLockTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final kind = ref.watch(lockKindProvider);
    final system = ref.watch(systemLockAvailableProvider);
    final on = kind.value != null;

    Future<void> change(bool want) async {
      // Both loaded: the switch is off until they are.
      final lock = ref.read(appLockProvider).requireValue;
      if (want) {
        if (system.requireValue) {
          if (!await lock.enableSystem('Turn on the lock')) return;
        } else {
          final pin = await showDialog<String>(
            context: context,
            builder: (_) => const SetPinDialog(),
          );
          if (pin == null) return;
          await lock.enablePin(pin);
        }
        ref.read(unlockedProvider.notifier).unlock();
      } else {
        if (!await unlockApp(context, lock, 'Turn off the lock')) return;
        await lock.disable();
      }
      ref.invalidate(lockKindProvider);
    }

    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Lock Micnote'),
      subtitle: Text(switch (kind.value) {
        LockKind.system =>
          'On: asks for your fingerprint, face or device PIN when Micnote '
              'opens and before a high-risk action.',
        LockKind.pin =>
          'On: asks for your Micnote PIN when it opens and before a '
              'high-risk action.',
        null =>
          'Off. When on, Micnote asks to be unlocked when it opens and '
              'before a high-risk action, such as sending an email.',
      }),
      value: on,
      onChanged: kind.hasValue && system.hasValue ? change : null,
    );
  }
}
