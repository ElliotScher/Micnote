// Hold-to-confirm (stage 4 §4.4): for high-risk actions the button has to be
// held for 1.5 s, a second, deliberate check. Letting go early does nothing.
// From the keyboard it's the same: Tab to it, then hold Space or Enter (or
// hold Ctrl/⌘+Enter anywhere on the confirm sheet, which calls start/stop).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class HoldToConfirmButton extends StatefulWidget {
  const HoldToConfirmButton({
    super.key,
    required this.label,
    required this.onConfirmed,
    this.hold = const Duration(milliseconds: 1500),
  });

  final String label;
  final VoidCallback onConfirmed;
  final Duration hold;

  @override
  State<HoldToConfirmButton> createState() => HoldToConfirmButtonState();
}

class HoldToConfirmButtonState extends State<HoldToConfirmButton>
    with SingleTickerProviderStateMixin {
  bool _focused = false;

  late final AnimationController _progress = AnimationController(
    vsync: this,
    duration: widget.hold,
  )..addStatusListener(_done);

  void _done(AnimationStatus s) {
    if (s == AnimationStatus.completed) {
      _progress.reset();
      widget.onConfirmed();
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  /// Starts filling, as a finger or a key goes down.
  void start() => _progress.forward(from: 0);

  /// Lets go: before it's full, it empties and nothing happens.
  void stop() {
    if (_progress.isAnimating) _progress.reverse();
  }

  static final _holdKeys = {
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
  };

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (!_holdKeys.contains(e.logicalKey)) return KeyEventResult.ignored;
    switch (e) {
      case KeyDownEvent():
        start();
      case KeyUpEvent():
        stop();
      default: // a key held down repeats: still holding
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: widget.label,
      hint: 'Press and hold to confirm',
      // Keyboard and screen readers: holding isn't possible there, so a
      // long press (or the platform's equivalent) confirms.
      onLongPress: widget.onConfirmed,
      child: Focus(
        onKeyEvent: _key,
        onFocusChange: (f) {
          setState(() => _focused = f);
          if (!f) stop();
        },
        // Raw pointer events: the hold starts the moment the finger is down.
        child: Listener(
          onPointerDown: (_) => start(),
          onPointerUp: (_) => stop(),
          onPointerCancel: (_) => stop(),
          child: AnimatedBuilder(
            animation: _progress,
            builder: (context, _) => Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  height: 48, // the smallest comfortable touch target
                  constraints: const BoxConstraints(minWidth: 160),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer,
                    borderRadius: BorderRadius.circular(24),
                    border: _focused
                        ? Border.all(color: scheme.onErrorContainer, width: 2)
                        : null,
                  ),
                ),
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: _progress.value,
                        heightFactor: 1,
                        child: ColoredBox(color: scheme.error),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Text(
                    widget.label,
                    style: TextStyle(
                      color: _progress.value > 0.5
                          ? scheme.onError
                          : scheme.onErrorContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
