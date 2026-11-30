// Hold-to-confirm (stage 4 §4.4): for high-risk actions the button has to be
// held for 1.5 s, a second, deliberate check. Letting go early does nothing.
import 'package:flutter/material.dart';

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
  State<HoldToConfirmButton> createState() => _HoldToConfirmButtonState();
}

class _HoldToConfirmButtonState extends State<HoldToConfirmButton>
    with SingleTickerProviderStateMixin {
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

  void _start() => _progress.forward(from: 0);
  void _stop() {
    if (_progress.isAnimating) _progress.reverse();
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
      // Raw pointer events: the hold starts the moment the finger is down.
      child: Listener(
        onPointerDown: (_) => _start(),
        onPointerUp: (_) => _stop(),
        onPointerCancel: (_) => _stop(),
        child: AnimatedBuilder(
          animation: _progress,
          builder: (context, _) => Stack(
            alignment: Alignment.center,
            children: [
              Container(
                height: 44,
                constraints: const BoxConstraints(minWidth: 160),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(22),
                ),
              ),
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(22),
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
    );
  }
}
