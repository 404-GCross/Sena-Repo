import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../utils/theme_utils.dart';
import 'app_shell.dart';
import 'feedback_dialog.dart';

class SteamLibraryPath extends StatefulWidget {
  final String path;
  final bool enabled;
  final TextStyle? style;

  const SteamLibraryPath({
    super.key,
    required this.path,
    required this.enabled,
    this.style,
  });

  @override
  State<SteamLibraryPath> createState() => _SteamLibraryPathState();
}

class _SteamLibraryPathState extends State<SteamLibraryPath> {
  final _portal = OverlayPortalController();
  Timer? _hideTimer;

  @override
  void didUpdateWidget(covariant SteamLibraryPath oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_portal.isShowing &&
        (!widget.enabled || widget.path != oldWidget.path)) {
      _hideTimer?.cancel();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _portal.hide();
      });
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!_portal.isShowing) return;
    _hideTimer = Timer(const Duration(milliseconds: 160), _portal.hide);
  }

  Future<void> _copyPath() async {
    await Clipboard.setData(ClipboardData(text: widget.path));
    if (!mounted) return;
    _hideTimer?.cancel();
    _portal.hide();
    await showFeedbackDialog(context, '路径已复制');
  }

  Widget _popup(BuildContext context, OverlayChildLayoutInfo info) {
    final target = MatrixUtils.transformRect(
      info.childPaintTransform,
      Offset.zero & info.childSize,
    );
    final insets =
        MediaQuery.paddingOf(context) + MediaQuery.viewInsetsOf(context);
    final bounds = insets
        .deflateRect(Offset.zero & info.overlaySize)
        .deflate(AppGap.sm);
    if (!widget.enabled || !bounds.overlaps(target) || bounds.width < 96) {
      return const SizedBox.shrink();
    }
    final layout = _PathPopupLayout(target, bounds);
    if (layout.maxHeight < 48) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return CustomSingleChildLayout(
      delegate: layout,
      child: MouseRegion(
        onEnter: (_) => _hideTimer?.cancel(),
        onExit: (_) => _scheduleHide(),
        child: Material(
          type: MaterialType.transparency,
          child: AppSurface(
            padding: EdgeInsets.all(layout.maxHeight < 78 ? 4 : 14),
            color: cs.surface.withValues(alpha: 0.96),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (bounds.width >= 200) ...[
                  Icon(Icons.folder_open_rounded, size: 18, color: cs.primary),
                  const SizedBox(width: AppGap.sm),
                ],
                Expanded(
                  child: SingleChildScrollView(
                    primary: false,
                    child: SelectableText(
                      widget.path,
                      style: AppText.bodySmall.copyWith(
                        color: sectionTextColor(context),
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppGap.sm),
                IconButton.filledTonal(
                  tooltip: '复制路径',
                  icon: const Icon(Icons.copy_rounded, size: 17),
                  onPressed: _copyPath,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return OverlayPortal.overlayChildLayoutBuilder(
      controller: _portal,
      overlayLocation: OverlayChildLocation.rootOverlay,
      overlayChildBuilder: _popup,
      child: MouseRegion(
        cursor: widget.enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (_) {
          _hideTimer?.cancel();
          if (widget.enabled && !_portal.isShowing) _portal.show();
        },
        onExit: (_) => _scheduleHide(),
        child: Text(
          widget.path,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: widget.style,
        ),
      ),
    );
  }
}

class _PathPopupLayout extends SingleChildLayoutDelegate {
  final Rect target;
  final Rect bounds;

  const _PathPopupLayout(this.target, this.bounds);

  double get above => target.top - AppGap.sm - bounds.top;
  double get below => bounds.bottom - target.bottom - AppGap.sm;
  double get maxHeight => math.max(above, below);

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(
      maxWidth: math.min(560, bounds.width),
      maxHeight: maxHeight,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = target.left.clamp(bounds.left, bounds.right - childSize.width);
    final y = childSize.height <= below
        ? target.bottom + AppGap.sm
        : target.top - AppGap.sm - childSize.height;
    return Offset(x.toDouble(), y);
  }

  @override
  bool shouldRelayout(_PathPopupLayout oldDelegate) =>
      target != oldDelegate.target || bounds != oldDelegate.bounds;
}
