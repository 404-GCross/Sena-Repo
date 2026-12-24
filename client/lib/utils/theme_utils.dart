/// Theme helpers — colors, typography, and spacing tokens.
library;

import "package:flutter/material.dart";

import "version.dart";

/// Family list used for every text style in the app.
///
/// The official Linux arm64 engine is built without fontconfig, and its
/// fallback font manager returns no typeface for missing characters
/// (`SkFontMgr_Custom::onMatchFamilyStyleCharacter` returns nullptr). Naming
/// CJK families explicitly is the only way those builds can resolve Chinese
/// glyphs, so the list is applied app-wide instead of per style.
const List<String> appFontFamilyFallback = [
  "Noto Sans CJK SC",
  "Noto Sans CJK JP",
  "Source Han Sans SC",
  "WenQuanYi Zen Hei",
  "WenQuanYi Micro Hei",
  "Microsoft YaHei",
  "PingFang SC",
  "sans-serif",
];

// ── Colors ──

Color appBackgroundTop(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF12161D)
        : const Color(0xFFF2F4F9);

Color appBackgroundBottom(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF171D25)
        : const Color(0xFFE8EBF2);

Color cardBg(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  return Theme.of(context).brightness == Brightness.dark
      ? cs.surfaceContainerHighest.withValues(alpha: 0.62)
      : cs.surface.withValues(alpha: 0.78);
}

/// Neutral divider for cards, independent of the accent colour.
Color cardBorder(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? Theme.of(context).colorScheme.outlineVariant.withValues(alpha: 0.68)
        : const Color(0xFFE3E7EE);

Color softShadowColor(BuildContext context) => Colors.black.withValues(
      alpha: Theme.of(context).brightness == Brightness.dark ? 0.20 : 0.08,
    );

Color sectionTextColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface;

Color sectionIconColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6);

Color subTextColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.7);

Color hintColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6);

/// Version badge colour by build channel: pre-releases orange, releases green,
/// unknown versions muted.
Color versionChannelColor(BuildContext context, String version) {
  switch (versionChannel(version)) {
    case "dev":
      return Colors.orange;
    case "release":
      return Colors.green;
    default:
      return hintColor(context);
  }
}

Color dimIconColor(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.55);

Color placeholderBg(BuildContext context) =>
    Theme.of(context).colorScheme.surfaceContainerHighest;

Color placeholderIcon(BuildContext context) =>
    Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.4);

// ── Typography scale ──

class AppText {
  AppText._();

  /// 9px — tab labels
  static const TextStyle tabLabel = TextStyle(fontSize: 9);

  /// 10px — badge counts
  static const TextStyle badge = TextStyle(fontSize: 10);

  /// 11px — tiny labels
  static const TextStyle caption = TextStyle(fontSize: 11);

  /// 12px — secondary metadata
  static const TextStyle label = TextStyle(fontSize: 12);

  /// 13px — metadata, tags
  static const TextStyle bodySmall = TextStyle(fontSize: 13);

  /// 14px — list / button text
  static const TextStyle bodyMedium = TextStyle(fontSize: 14);

  /// 15px — normal body text
  static const TextStyle body = TextStyle(fontSize: 15);

  /// 16px — section headers
  static const TextStyle section =
      TextStyle(fontSize: 16, fontWeight: FontWeight.w600);

  /// 17px — card titles
  static const TextStyle title =
      TextStyle(fontSize: 17, fontWeight: FontWeight.w600);

  /// 18px — content titles
  static const TextStyle subtitle = TextStyle(fontSize: 18);

  /// 22px — page / dialog titles
  static const TextStyle headline =
      TextStyle(fontSize: 22, fontWeight: FontWeight.bold);

  /// 24px — large page titles
  static const TextStyle pageTitle =
      TextStyle(fontSize: 24, fontWeight: FontWeight.bold);

  /// 28px — hero display
  static const TextStyle display =
      TextStyle(fontSize: 28, fontWeight: FontWeight.bold);
}

// ── Spacing scale (multiples of 4) ──

class AppGap {
  AppGap._();
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}
