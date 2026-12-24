import 'package:flutter/material.dart';
import 'app_shell.dart';
import '../utils/theme_utils.dart';
import '../utils/source_icons.dart';

List<String> classicScrapers(List<String> order) => order.where((s) => s != 'nextmoe').toList();

List<String> reorderScrapers(List<String> order, int from, int to) {
  final sources = classicScrapers(order);
  sources.insert(to, sources.removeAt(from));
  return [...sources, 'nextmoe'];
}

class ScraperModePicker extends StatelessWidget {
  final String value;
  final ValueChanged<String> onChanged;
  const ScraperModePicker(this.value, this.onChanged, {super.key});
  static const _modeSlideDuration = Duration(milliseconds: 380);

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = AppGap.sm;
        final total = (constraints.maxWidth - gap).clamp(0.0, double.infinity);
        // Narrow screens get a gentler split so both labels stay readable.
        final selectedFraction = constraints.maxWidth < 360 ? 0.62 : 0.7;
        final selectorWidth = total * selectedFraction;
        final otherWidth = total - selectorWidth;
        final classicWidth = value == "classic" ? selectorWidth : otherWidth;
        final nextmoeWidth = total - classicWidth;
        return Row(
          children: [
            AnimatedContainer(
              duration: _modeSlideDuration,
              curve: Curves.easeInOutCubic,
              width: classicWidth,
              child: _scraperModeCard(context, "classic", "普通模式"),
            ),
            const SizedBox(width: gap),
            AnimatedContainer(
              duration: _modeSlideDuration,
              curve: Curves.easeInOutCubic,
              width: nextmoeWidth,
              child: _scraperModeCard(context, "nextmoe", "NextMoe 模式"),
            ),
          ],
        );
      },
    );
  }

  Widget _scraperModeCard(BuildContext context, String mode, String label) {
    final selected = value == mode;
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => onChanged(mode),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: selected ? cs.primary.withValues(alpha: 0.12) : cardBg(context),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? cs.primary.withValues(alpha: 0.55) : cardBorder(context),
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
              size: 18,
              color: selected ? cs.primary : hintColor(context),
            ),
            const SizedBox(width: AppGap.sm),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  label,
                  maxLines: 1,
                  style: AppText.bodySmall.copyWith(
                    fontWeight: FontWeight.w700,
                    color: selected ? cs.primary : subTextColor(context),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Widget scraperSourceIcon(BuildContext context, String source, {double size = 22}) {
  final asset = sourceIconAsset(source);
  if (asset != null) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(size == 20 ? AppRadius.sm : 6),
      child: Image.asset(asset, width: size, height: size, fit: BoxFit.cover),
    );
  }
  return Icon(
    source == "vndb_kana" ? Icons.menu_book_rounded : Icons.public_rounded,
    size: size,
    color: source == "vndb_kana" ? Colors.indigo : hintColor(context),
  );
}
