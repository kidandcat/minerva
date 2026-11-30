import 'dart:async';

import 'package:flutter/widgets.dart';

/// Hides the mouse cursor once it has rested [delay] over [child]: after that long with no
/// movement (hover, drag or press) inside it, [onIdle] runs once. The desktop gives it
/// NSCursor.setHiddenUntilMouseMoves (DesktopWindow.hideCursor), so the cursor comes back by itself
/// at the next movement, wherever it goes, and nothing has to be restored here. The child takes
/// the pointer as before: this only listens.
class IdleCursorHider extends StatefulWidget {
  const IdleCursorHider({
    super.key,
    required this.onIdle,
    required this.child,
    this.enabled = true,
    this.delay = const Duration(seconds: 3),
  });

  final VoidCallback onIdle;
  final Widget child;

  /// Off (e.g. while the panel morphs into the orb): no timer runs.
  final bool enabled;
  final Duration delay;

  @override
  State<IdleCursorHider> createState() => _IdleCursorHiderState();
}

class _IdleCursorHiderState extends State<IdleCursorHider> {
  Timer? _timer;

  void _moved() {
    _timer?.cancel();
    _timer = widget.enabled ? Timer(widget.delay, _idle) : null;
  }

  void _idle() {
    _timer = null;
    if (mounted && widget.enabled) widget.onIdle();
  }

  void _left() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void didUpdateWidget(IdleCursorHider old) {
    super.didUpdateWidget(old);
    if (!widget.enabled) _left();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
        opaque: false,
        hitTestBehavior: HitTestBehavior.translucent,
        onEnter: (_) => _moved(),
        onHover: (_) => _moved(),
        onExit: (_) => _left(),
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => _moved(),
          onPointerMove: (_) => _moved(),
          onPointerUp: (_) => _moved(),
          child: widget.child,
        ),
      );
}
