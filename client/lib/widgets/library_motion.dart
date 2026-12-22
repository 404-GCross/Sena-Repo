import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'app_motion.dart';

class LibraryEntrance extends StatefulWidget {
  const LibraryEntrance({super.key, this.ready = true, required this.child});

  final bool ready;
  final Widget child;

  @override
  State<LibraryEntrance> createState() => _LibraryEntranceState();
}

class _LibraryEntranceState extends State<LibraryEntrance>
    with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(
    vsync: this,
    duration: AppMotion.entrance,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(LibraryEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ready != widget.ready) _sync();
  }

  void _sync() {
    if (MediaQuery.disableAnimationsOf(context) ||
        (!widget.ready && _clock.isAnimating)) {
      _clock.value = 1;
    } else if (widget.ready && _clock.isDismissed) {
      _clock.forward();
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollStartNotification>(
      onNotification: (event) {
        if (_clock.isAnimating) _clock.value = 1;
        return false;
      },
      child: _EntranceClock(clock: _clock.view, child: widget.child),
    );
  }
}

class _EntranceClock extends InheritedWidget {
  const _EntranceClock({required this.clock, required super.child});

  final Animation<double> clock;

  @override
  bool updateShouldNotify(_EntranceClock oldWidget) => oldWidget.clock != clock;
}

class LibraryCardMotion extends StatefulWidget {
  const LibraryCardMotion({
    super.key,
    required this.index,
    required this.onTap,
    required this.builder,
    this.hoverScale = 1.025,
  });

  final int index;
  final VoidCallback onTap;
  final Widget Function(bool hovered) builder;
  final double hoverScale;

  @override
  State<LibraryCardMotion> createState() => _LibraryCardMotionState();
}

class _LibraryCardMotionState extends State<LibraryCardMotion>
    with SingleTickerProviderStateMixin {
  late final _scale = AnimationController.unbounded(vsync: this, value: 1);
  bool _hovered = false;
  bool _reduced = false;
  PointerDownEvent? _press;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.disableAnimationsOf(context);
    if (_reduced) _scale.value = 1;
  }

  void _updateScale() {
    if (_reduced) return;
    final pressed = _press != null;
    AppMotion.springTo(
      _scale,
      pressed
          ? .956
          : _hovered
          ? widget.hoverScale
          : 1,
      pressed ? AppMotion.press : AppMotion.release,
    );
  }

  void _hover(bool value) {
    setState(() => _hovered = value);
    if (!value) _press = null;
    _updateScale();
  }

  void _release(PointerEvent event) {
    if (_press?.pointer != event.pointer) return;
    _press = null;
    _updateScale();
  }

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entrance = context
        .dependOnInheritedWidgetOfExactType<_EntranceClock>()
        ?.clock;
    final delay = widget.index.clamp(0, 6) * .06;
    return MouseRegion(
      onEnter: (_) => _hover(true),
      onExit: (_) => _hover(false),
      child: Listener(
        onPointerDown: (event) {
          if (event.buttons != kPrimaryButton || _press != null) return;
          _press = event;
          _updateScale();
        },
        onPointerMove: (event) {
          final down = _press;
          if (down != null &&
              (down.position - event.position).distance > kTouchSlop) {
            _release(event);
          }
        },
        onPointerCancel: _release,
        onPointerUp: _release,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedBuilder(
            animation: Listenable.merge([_scale, entrance]),
            child: widget.builder(_hovered),
            builder: (context, child) {
              final t = _reduced
                  ? 1.0
                  : (((entrance?.value ?? 1.0) - delay) / .64).clamp(0.0, 1.0);
              final remaining = 1 - AppMotion.settle.transform(t);
              return Transform.translate(
                offset: Offset(0, 14 * remaining),
                child: Transform.scale(
                  scale: _scale.value * (1 - .04 * remaining),
                  child: Opacity(
                    opacity: AppMotion.curve.transform(t),
                    child: child,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
