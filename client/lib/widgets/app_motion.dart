import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:flutter/services.dart' show PredictiveBackEvent;

abstract final class AppMotion {
  static const fast = Duration(milliseconds: 180);
  static const normal = Duration(milliseconds: 280);
  static const curve = Curves.easeOutCubic;
  static const slide = Cubic(.2, .76, .18, 1);
  static const settle = Cubic(.23, .86, .25, 1.085);
  static const pop = Duration(milliseconds: 330);
  static const page = Duration(milliseconds: 365);
  static const back = Duration(milliseconds: 305);
  static const entrance = Duration(milliseconds: 460);

  static bool get _disabled => WidgetsBinding
      .instance
      .platformDispatcher
      .accessibilityFeatures
      .disableAnimations;

  static final tabs = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 345),
    bounce: .2,
  );
  static final press = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 150),
    bounce: .17,
  );
  static final release = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 265),
    bounce: .4,
  );

  static void springTo(
    AnimationController controller,
    double target,
    SpringDescription spring,
  ) {
    controller.animateWith(
      SpringSimulation(
        spring,
        controller.value,
        target,
        controller.velocity,
        snapToEnd: true,
        tolerance: const Tolerance(distance: .0005, velocity: .02),
      ),
    );
  }

  static AnimationStyle sheet(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context)
      ? AnimationStyle.noAnimation
      : const AnimationStyle(
          curve: slide,
          reverseCurve: Curves.easeOutCubic,
          duration: pop,
          reverseDuration: fast,
        );

  static const routes = PageTransitionsTheme(
    builders: {
      TargetPlatform.android: _PageMotionBuilder(),
      TargetPlatform.windows: _PageMotionBuilder(desktop: true),
      TargetPlatform.linux: _PageMotionBuilder(desktop: true),
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.macOS: _MacPageTransitionsBuilder(),
    },
  );
}

class _PageMotionBuilder extends PageTransitionsBuilder {
  const _PageMotionBuilder({this.desktop = false});
  final bool desktop;

  @override
  Duration get transitionDuration => AppMotion._disabled
      ? Duration.zero
      : desktop
      ? AppMotion.normal
      : AppMotion.page;

  @override
  Duration get reverseTransitionDuration => AppMotion._disabled
      ? Duration.zero
      : desktop
      ? AppMotion.fast
      : AppMotion.back;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return _PageMotion(
      route: route,
      primary: animation,
      secondary: secondaryAnimation,
      desktop: desktop,
      child: child,
    );
  }
}

// The wallpaper stays below the Navigator. Only paint the exposed part of the
// previous route so its controls never show through the incoming page.
class _ExposedPage extends CustomClipper<Rect> {
  const _ExposedPage(this.covered, {this.rtl = false});
  final double covered;
  final bool rtl;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(
    rtl ? size.width * covered : 0,
    0,
    size.width * (1 - covered),
    size.height,
  );

  @override
  bool shouldReclip(_ExposedPage oldClipper) =>
      covered != oldClipper.covered || rtl != oldClipper.rtl;
}

class _MacPageTransitionsBuilder extends CupertinoPageTransitionsBuilder {
  const _MacPageTransitionsBuilder();

  @override
  Duration get transitionDuration =>
      AppMotion._disabled ? Duration.zero : super.transitionDuration;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return Offstage(
        offstage:
            animation.status == AnimationStatus.reverse ||
            secondaryAnimation.status == AnimationStatus.forward ||
            secondaryAnimation.isCompleted,
        child: child,
      );
    }
    return _MacPageClip(
      secondary: secondaryAnimation,
      linear: route.popGestureInProgress,
      // Keep parallax inside the moving viewport. Otherwise a second push
      // shifts a still-entering page across the first page's clip boundary.
      buildPage: (parallax) => super.buildTransitions(
        route,
        context,
        animation,
        kAlwaysDismissedAnimation,
        ClipRect(
          child: FractionalTranslation(
            translation: Offset(parallax, 0),
            transformHitTests: false,
            child: child,
          ),
        ),
      ),
    );
  }
}

class _MacPageClip extends StatefulWidget {
  const _MacPageClip({
    required this.secondary,
    required this.linear,
    required this.buildPage,
  });

  final Animation<double> secondary;
  final bool linear;
  final Widget Function(double parallax) buildPage;

  @override
  State<_MacPageClip> createState() => _MacPageClipState();
}

class _MacPageClipState extends State<_MacPageClip> {
  // Match the incoming Cupertino page's leading edge, not the slower parallax
  // of the outgoing page. Keep the curve direction when a push reverses early.
  CurvedAnimation _edge() => CurvedAnimation(
    parent: widget.secondary,
    curve: Curves.fastEaseInToSlowEaseOut,
    reverseCurve: Curves.fastEaseInToSlowEaseOut.flipped,
  );

  late CurvedAnimation _covered = _edge();

  @override
  void didUpdateWidget(_MacPageClip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.secondary != oldWidget.secondary) {
      _covered.dispose();
      _covered = _edge();
    }
  }

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final covered = widget.linear ? widget.secondary.value : _covered.value;
    return ClipRect(
      clipper: _ExposedPage(covered, rtl: rtl),
      child: widget.buildPage(covered * (rtl ? .25 : -.25)),
    );
  }

  @override
  void dispose() {
    _covered.dispose();
    super.dispose();
  }
}

class MacDetailRoute extends MaterialPageRoute<void> {
  MacDetailRoute({required super.builder, required this.reduced});

  final bool reduced;
  final _arrived = ValueNotifier(false);

  @override
  Duration get transitionDuration =>
      reduced ? Duration.zero : super.transitionDuration;

  @override
  Duration get reverseTransitionDuration =>
      reduced ? Duration.zero : super.reverseTransitionDuration;

  @override
  void install() {
    super.install();
    // Flutter temporarily completes the route proxy during offstage Hero layout.
    controller!.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _arrived.value = true;
  }

  Widget artworkFrame(
    BuildContext context,
    Widget child,
    int? frame,
    bool synchronous,
  ) {
    if (reduced || MediaQuery.disableAnimationsOf(context)) return child;
    return ValueListenableBuilder<bool>(
      valueListenable: _arrived,
      child: child,
      builder: (context, arrived, image) => TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: arrived && frame != null ? 1 : 0),
        duration: AppMotion.fast,
        curve: AppMotion.curve,
        builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
        child: image,
      ),
    );
  }

  @override
  void dispose() {
    controller!.removeStatusListener(_onStatus);
    _arrived.dispose();
    super.dispose();
  }
}

class _PageMotion extends StatefulWidget {
  const _PageMotion({
    required this.route,
    required this.primary,
    required this.secondary,
    required this.desktop,
    required this.child,
  });

  final PageRoute<dynamic> route;
  final Animation<double> primary, secondary;
  final bool desktop;
  final Widget child;

  @override
  State<_PageMotion> createState() => _PageMotionState();
}

class _PageMotionState extends State<_PageMotion> with WidgetsBindingObserver {
  late CurvedAnimation _front, _back;

  CurvedAnimation _curve(Animation<double> parent) => CurvedAnimation(
    parent: parent,
    curve: AppMotion.slide,
    reverseCurve: AppMotion.slide.flipped,
  );

  @override
  void initState() {
    super.initState();
    _front = _curve(widget.primary);
    _back = _curve(widget.secondary);
    if (!widget.desktop) WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(_PageMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.primary != widget.primary) {
      _front.dispose();
      _front = _curve(widget.primary);
    }
    if (oldWidget.secondary != widget.secondary) {
      _back.dispose();
      _back = _curve(widget.secondary);
    }
    if (oldWidget.desktop != widget.desktop) {
      if (widget.desktop) {
        WidgetsBinding.instance.removeObserver(this);
      } else {
        WidgetsBinding.instance.addObserver(this);
      }
    }
  }

  @override
  void dispose() {
    if (!widget.desktop) WidgetsBinding.instance.removeObserver(this);
    _front.dispose();
    _back.dispose();
    super.dispose();
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    final route = widget.route;
    if (backEvent.isButtonEvent ||
        !route.isCurrent ||
        !route.popGestureEnabled) {
      return false;
    }
    route.handleStartBackGesture(progress: 1 - backEvent.progress);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) {
    widget.route.handleUpdateBackGestureProgress(
      progress: 1 - backEvent.progress,
    );
  }

  @override
  void handleCancelBackGesture() => widget.route.handleCancelBackGesture();

  @override
  void handleCommitBackGesture() {
    final route = widget.route;
    final navigator = route.navigator;
    if (navigator == null) return;
    // The default predictive zoom restarts at full size; slide from the finger's last position instead.
    if (route.isCurrent) navigator.pop();
    if (route.isCurrent || !widget.primary.isAnimating) {
      navigator.didStopUserGesture();
    } else {
      route.completed.whenComplete(() {
        if (navigator.mounted) navigator.didStopUserGesture();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final width = MediaQuery.sizeOf(context).width;
    final distance = widget.desktop ? (width * .14).clamp(0.0, 112.0) : width;
    return AnimatedBuilder(
      animation: Listenable.merge([_front, _back]),
      child: widget.child,
      builder: (context, child) {
        final gesture = widget.route.popGestureInProgress;
        final front = reduced
            ? 1.0
            : gesture
            ? widget.primary.value
            : _front.value;
        final back = reduced
            ? 0.0
            : gesture
            ? widget.secondary.value
            : _back.value;
        final page = Transform.translate(
          offset: Offset(distance * (1 - front - .30 * back), 0),
          child: Opacity(
            opacity: widget.desktop ? front * (1 - back) : 1,
            child: Stack(
              fit: StackFit.expand,
              children: [
                child!,
                if (back > 0)
                  IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black.withValues(
                        alpha: (widget.desktop ? .1 : .21) * back,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
        return ClipRect(
          clipper: !widget.desktop && back > 0 ? _ExposedPage(back) : null,
          child: page,
        );
      },
    );
  }
}

class MotionTabStack extends StatefulWidget {
  const MotionTabStack({
    super.key,
    required this.index,
    required this.children,
    required this.desktop,
  });

  final int index;
  final List<Widget> children;
  final bool desktop;

  @override
  State<MotionTabStack> createState() => _MotionTabStackState();
}

class _MotionTabStackState extends State<MotionTabStack>
    with TickerProviderStateMixin {
  final _offsets = <AnimationController>[];
  bool _reduced = false;
  bool _mac = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.disableAnimationsOf(context);
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    if (_reduced || _offsets.isEmpty || mac != _mac) _reset();
    _mac = mac;
  }

  void _reset() {
    while (_offsets.length > widget.children.length) {
      _offsets.removeLast().dispose();
    }
    while (_offsets.length < widget.children.length) {
      _offsets.add(AnimationController.unbounded(vsync: this));
    }
    for (var i = 0; i < _offsets.length; i++) {
      _offsets[i].value = (i - widget.index).sign.toDouble();
    }
  }

  @override
  void didUpdateWidget(MotionTabStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_reduced || _offsets.length != widget.children.length) {
      _reset();
    } else if (oldWidget.index != widget.index) {
      final direction = (widget.index - oldWidget.index).sign.toDouble();
      final incoming = _offsets[widget.index];
      if (_mac) {
        _slideTabs(incoming, direction);
        return;
      }
      if (!incoming.isAnimating) incoming.value = direction;
      AppMotion.springTo(_offsets[oldWidget.index], -direction, AppMotion.tabs);
      AppMotion.springTo(incoming, 0, AppMotion.tabs);
    }
  }

  void _slideTabs(AnimationController incoming, double direction) {
    // A third selection can arrive while two panes are already partly visible.
    // Join the new pane to their exposed edge and move the whole strip together.
    for (final offset in _offsets) {
      offset.stop();
    }
    final visible = _offsets.where((offset) => offset.value.abs() < 1).toList();
    if (!visible.contains(incoming)) {
      var edge = 0.0;
      for (final pane in visible) {
        if (pane.value * direction > edge) edge = pane.value * direction;
      }
      incoming.value = direction * (edge + 1);
      visible.add(incoming);
    }
    final shift = incoming.value;
    for (final pane in visible) {
      pane.animateTo(
        (pane.value - shift).roundToDouble(),
        duration: AppMotion.normal,
        curve: AppMotion.slide,
      );
    }
  }

  @override
  void dispose() {
    for (final controller in _offsets) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [for (var i = 0; i < widget.children.length; i++) _tab(i)],
      ),
    );
  }

  Widget _tab(int index) {
    final active = widget.index == index;
    final controller = _offsets[index];
    return AnimatedBuilder(
      animation: controller,
      child: ExcludeFocus(
        excluding: !active,
        child: ExcludeSemantics(
          excluding: !active,
          child: RepaintBoundary(child: widget.children[index]),
        ),
      ),
      builder: (context, child) {
        final x = controller.value;
        final depth = x.abs().clamp(0.0, 1.0);
        final hidden = !active && depth == 1;
        return Offstage(
          offstage: hidden,
          child: TickerMode(
            enabled: !hidden,
            child: IgnorePointer(
              ignoring: !active || depth > .04,
              child: FractionalTranslation(
                translation: Offset(x * (widget.desktop && !_mac ? .12 : 1), 0),
                child: _mac
                    ? ClipRect(child: child)
                    : Transform.scale(
                        scale: 1 - depth * (widget.desktop ? .025 : .06),
                        child: Opacity(opacity: 1 - depth, child: child),
                      ),
              ),
            ),
          ),
        );
      },
    );
  }
}
