part of '../game_edit_screen.dart';

class _CoverPickerHeader extends StatelessWidget {
  final String sourceName;
  final int count;
  final bool compact;

  const _CoverPickerHeader({
    required this.sourceName,
    required this.count,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(AppRadius.sm),
          ),
          child: Icon(Icons.image_outlined, size: 20, color: cs.primary),
        ),
        const SizedBox(width: AppGap.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "选择 $sourceName 封面",
                style: compact
                    ? AppText.title.copyWith(fontWeight: FontWeight.w800)
                    : AppText.headline,
              ),
              const SizedBox(height: 4),
              Text(
                "该来源提供多张竖版封面，选一张应用到游戏。",
                style: (compact ? AppText.caption : AppText.bodySmall)
                    .copyWith(color: hintColor(context)),
              ),
            ],
          ),
        ),
        AppStatusPill(
          icon: Icons.collections_rounded,
          label: "$count 张",
          color: Colors.green,
        ),
      ],
    );
  }
}

class _CoverCandidateTile extends StatelessWidget {
  final String url;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _CoverCandidateTile({
    required this.url,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(AppRadius.md);
    return MergeSemantics(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: selected ? cs.primary : cardBorder(context),
                  width: selected ? 2 : 1,
                ),
              ),
              child: ClipRRect(
                borderRadius: radius,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.network(
                      url,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(
                        color: placeholderBg(context),
                        child: Icon(
                          Icons.broken_image_outlined,
                          color: placeholderIcon(context),
                        ),
                      ),
                    ),
                    if (selected)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: cs.primary,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.check_rounded,
                            size: 13,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    Material(
                      type: MaterialType.transparency,
                      borderRadius: radius,
                      child: InkWell(borderRadius: radius, onTap: onTap),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppText.caption.copyWith(
              color: selected ? cs.primary : hintColor(context),
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _CoverCandidateGrid extends StatelessWidget {
  final List<String> covers;
  final int selectedIndex;
  final double tileWidth;
  final double tileHeight;
  final ValueChanged<int> onSelect;

  const _CoverCandidateGrid({
    required this.covers,
    required this.selectedIndex,
    required this.tileWidth,
    required this.tileHeight,
    required this.onSelect,
  });

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: tileWidth,
        mainAxisExtent: tileHeight,
        crossAxisSpacing: AppGap.md,
        mainAxisSpacing: AppGap.md,
      ),
      itemCount: covers.length,
      itemBuilder: (context, index) => _CoverCandidateTile(
        url: covers[index],
        label: "封面 ${index + 1}",
        selected: index == selectedIndex,
        onTap: () => onSelect(index),
      ),
    );
  }
}

class _CoverPickerActions extends StatelessWidget {
  final VoidCallback onSkip;
  final VoidCallback onApply;

  const _CoverPickerActions({
    required this.onSkip,
    required this.onApply,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: AppActionButton(
            icon: Icons.close_rounded,
            label: "跳过",
            color: hintColor(context),
            onPressed: onSkip,
          ),
        ),
        const SizedBox(width: AppGap.sm),
        Expanded(
          flex: 2,
          child: AppActionButton(
            icon: Icons.check_rounded,
            label: "应用所选封面",
            filled: true,
            onPressed: onApply,
          ),
        ),
      ],
    );
  }
}

class _CoverPickerDialog extends StatefulWidget {
  final List<String> covers;
  final String sourceName;

  const _CoverPickerDialog({
    required this.covers,
    required this.sourceName,
  });

  @override
  State<_CoverPickerDialog> createState() => _CoverPickerDialogState();
}

class _CoverPickerDialogState extends State<_CoverPickerDialog> {
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final dialogWidth = size.width > 1008 ? 900.0 : size.width - 48;
    final dialogHeight = size.height > 728 ? 660.0 : size.height - 48;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: SizedBox(
        width: dialogWidth,
        height: dialogHeight,
        child: AppSurface(
          radius: AppRadius.xl,
          blur: true,
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.xl),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
                  child: _CoverPickerHeader(
                    sourceName: widget.sourceName,
                    count: widget.covers.length,
                  ),
                ),
                Divider(height: 1, color: cardBorder(context)),
                Expanded(
                  child: _CoverCandidateGrid(
                    covers: widget.covers,
                    selectedIndex: _selectedIndex,
                    tileWidth: 150,
                    tileHeight: 240,
                    onSelect: (index) =>
                        setState(() => _selectedIndex = index),
                  ),
                ),
                Divider(height: 1, color: cardBorder(context)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
                  child: _CoverPickerActions(
                    onSkip: () => Navigator.pop(context),
                    onApply: () => Navigator.pop(
                      context,
                      widget.covers[_selectedIndex],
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

class _CoverPickerSheet extends StatefulWidget {
  final List<String> covers;
  final String sourceName;

  const _CoverPickerSheet({
    required this.covers,
    required this.sourceName,
  });

  @override
  State<_CoverPickerSheet> createState() => _CoverPickerSheetState();
}

class _CoverPickerSheetState extends State<_CoverPickerSheet> {
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    return _imagePickerSheet(context, [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 14),
                    child: _CoverPickerHeader(
                      sourceName: widget.sourceName,
                      count: widget.covers.length,
                      compact: true,
                    ),
                  ),
                  Divider(height: 1, color: cardBorder(context)),
                  Expanded(
                    child: _CoverCandidateGrid(
                      covers: widget.covers,
                      selectedIndex: _selectedIndex,
                      tileWidth: 130,
                      tileHeight: 210,
                      onSelect: (index) =>
                          setState(() => _selectedIndex = index),
                    ),
                  ),
                  Divider(height: 1, color: cardBorder(context)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    child: _CoverPickerActions(
                      onSkip: () => Navigator.pop(context),
                      onApply: () => Navigator.pop(
                        context,
                        widget.covers[_selectedIndex],
                      ),
                    ),
                  ),
    ]);
  }
}

Widget _imagePickerSheet(BuildContext context, List<Widget> content) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final sheetHeight = size.height * (size.height < 720 ? 0.88 : 0.78);

    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Container(
            height: sheetHeight,
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(28),
              ),
              border: Border(
                top: BorderSide(color: cardBorder(context)),
              ),
              boxShadow: [
                BoxShadow(
                  color: softShadowColor(context),
                  blurRadius: 30,
                  offset: const Offset(0, -10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(28),
              ),
              child: Column(
                children: [
                  const SizedBox(height: AppGap.sm),
                  Container(
                    width: 44,
                    height: 5,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  ...content,
                ],
              ),
            ),
          ),
        ),
      ),
    );
}

class _HeroBackgroundPickerDialog extends StatefulWidget {
  final List<String> screenshots;
  final String sourceName;

  const _HeroBackgroundPickerDialog({
    required this.screenshots,
    required this.sourceName,
  });

  @override
  State<_HeroBackgroundPickerDialog> createState() =>
      _HeroBackgroundPickerDialogState();
}

class _HeroBackgroundPickerDialogState
    extends State<_HeroBackgroundPickerDialog> {
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final dialogWidth = size.width > 1008 ? 960.0 : size.width - 48;
    final dialogHeight = size.height > 728 ? 680.0 : size.height - 48;
    final selectedUrl = widget.screenshots[_selectedIndex];

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: SizedBox(
        width: dialogWidth,
        height: dialogHeight,
        child: AppSurface(
          radius: AppRadius.xl,
          blur: true,
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
                  child: Row(
                    children: [
                      _HeroPickerIcon(color: cs.primary),
                      const SizedBox(width: AppGap.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "选择 ${widget.sourceName} 背景",
                              style: AppText.headline,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              "预览裁切效果，再选择要应用的背景。",
                              style: AppText.bodySmall.copyWith(
                                color: hintColor(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                      AppStatusPill(
                        icon: Icons.collections_rounded,
                        label: "${widget.screenshots.length} 张",
                        color: Colors.green,
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: cardBorder(context)),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          flex: 3,
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 520),
                              child: _HeroPreviewCard(
                                url: selectedUrl,
                                label: "当前预览：背景 ${_selectedIndex + 1}",
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: AppGap.lg),
                        SizedBox(
                          width: 286,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      "候选背景",
                                      style: AppText.section.copyWith(
                                        color: cs.onSurface,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    "点击切换预览",
                                    style: AppText.caption.copyWith(
                                      color: hintColor(context),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppGap.md),
                              Expanded(
                                child: ListView.separated(
                                  itemCount: widget.screenshots.length,
                                  separatorBuilder: (_, __) =>
                                      const SizedBox(height: AppGap.sm),
                                  itemBuilder: (context, index) =>
                                      _HeroCandidateTile(
                                    url: widget.screenshots[index],
                                    label: "背景 ${index + 1}",
                                    selected: index == _selectedIndex,
                                    onTap: () =>
                                        setState(() => _selectedIndex = index),
                                  ),
                                ),
                              ),
                              const SizedBox(height: AppGap.md),
                              const _HeroPickerHint(),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, color: cardBorder(context)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      AppActionButton(
                        icon: Icons.close_rounded,
                        label: "跳过",
                        color: hintColor(context),
                        onPressed: () => Navigator.pop(context),
                      ),
                      const SizedBox(width: AppGap.sm),
                      AppActionButton(
                        icon: Icons.check_rounded,
                        label: "应用所选背景",
                        filled: true,
                        onPressed: () => Navigator.pop(context, selectedUrl),
                      ),
                    ],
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

class _HeroBackgroundPickerSheet extends StatefulWidget {
  final List<String> screenshots;
  final String sourceName;

  const _HeroBackgroundPickerSheet({
    required this.screenshots,
    required this.sourceName,
  });

  @override
  State<_HeroBackgroundPickerSheet> createState() =>
      _HeroBackgroundPickerSheetState();
}

class _HeroBackgroundPickerSheetState
    extends State<_HeroBackgroundPickerSheet> {
  int _selectedIndex = 0;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final selectedUrl = widget.screenshots[_selectedIndex];
    return _imagePickerSheet(context, [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 14),
                    child: Row(
                      children: [
                        _HeroPickerIcon(color: cs.primary),
                        const SizedBox(width: AppGap.md),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                "选择 ${widget.sourceName} 背景",
                                style: AppText.title.copyWith(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                "预览裁切效果，再选择要应用的背景。",
                                style: AppText.caption.copyWith(
                                  color: hintColor(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                        AppStatusPill(
                          icon: Icons.collections_rounded,
                          label: "${widget.screenshots.length} 张",
                          color: Colors.green,
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: cardBorder(context)),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _HeroPreviewCard(
                            url: selectedUrl,
                            label: "当前预览：背景 ${_selectedIndex + 1}",
                          ),
                          const SizedBox(height: AppGap.lg),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  "候选背景",
                                  style: AppText.section.copyWith(
                                    color: cs.onSurface,
                                  ),
                                ),
                              ),
                              Text(
                                "横向滑动查看更多",
                                style: AppText.caption.copyWith(
                                  color: hintColor(context),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: AppGap.md),
                          SizedBox(
                            height: 92,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: widget.screenshots.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(width: AppGap.sm),
                              itemBuilder: (context, index) =>
                                  _HeroCandidateTile(
                                url: widget.screenshots[index],
                                label: "背景 ${index + 1}",
                                selected: index == _selectedIndex,
                                width: 176,
                                onTap: () =>
                                    setState(() => _selectedIndex = index),
                              ),
                            ),
                          ),
                          const SizedBox(height: AppGap.md),
                          const _HeroPickerHint(),
                        ],
                      ),
                    ),
                  ),
                  Divider(height: 1, color: cardBorder(context)),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    child: Row(
                      children: [
                        Expanded(
                          child: AppActionButton(
                            icon: Icons.close_rounded,
                            label: "跳过",
                            color: hintColor(context),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ),
                        const SizedBox(width: AppGap.sm),
                        Expanded(
                          flex: 2,
                          child: AppActionButton(
                            icon: Icons.check_rounded,
                            label: "应用所选背景",
                            filled: true,
                            onPressed: () =>
                                Navigator.pop(context, selectedUrl),
                          ),
                        ),
                      ],
                    ),
                  ),
    ]);
  }
}

class _HeroPickerIcon extends StatelessWidget {
  final Color color;

  const _HeroPickerIcon({required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Icon(Icons.wallpaper_rounded, color: color, size: 21),
    );
  }
}

class _HeroPreviewCard extends StatelessWidget {
  final String url;
  final String label;

  const _HeroPreviewCard({
    required this.url,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final image = ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: _HeroNetworkImage(url: url),
    );
    return AppSurface(
      radius: AppRadius.lg,
      padding: const EdgeInsets.all(AppGap.sm),
      color: cardBg(context),
      child: Column(
        // Hug the content: the card is centred in the dialog, so it must not
        // stretch to the full available height and leave a blank block below.
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Keep the frame at the ratio the app actually stores, so a 16:9
          // source shows up complete instead of being cropped by the layout.
          AspectRatio(aspectRatio: 16 / 9, child: image),
          const SizedBox(height: AppGap.sm),
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: AppText.caption.copyWith(
                    color: cs.primary,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Text(
                "16:9 裁切",
                style: AppText.caption.copyWith(color: hintColor(context)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HeroCandidateTile extends StatelessWidget {
  final String url;
  final String label;
  final bool selected;
  final double? width;
  final VoidCallback onTap;

  const _HeroCandidateTile({
    required this.url,
    required this.label,
    required this.selected,
    required this.onTap,
    this.width,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      width: width,
      child: Material(
        color: selected ? cs.primary.withValues(alpha: 0.12) : cardBg(context),
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.md),
          onTap: onTap,
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.curve,
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(
                color: selected ? cs.primary : cardBorder(context),
                width: selected ? 1.4 : 1,
              ),
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: SizedBox(
                    // 16:9 so candidates are not cropped sideways like the final asset.
                    width: 80,
                    height: 45,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _HeroNetworkImage(url: url),
                        if (selected)
                          Positioned(
                            top: 3,
                            right: 3,
                            child: Container(
                              padding: const EdgeInsets.all(2),
                              decoration: BoxDecoration(
                                color: cs.primary,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.check_rounded,
                                size: 11,
                                color: Colors.white,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: AppGap.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodySmall.copyWith(
                          color: selected ? cs.primary : cs.onSurface,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        "候选背景",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.caption.copyWith(
                          color: hintColor(context),
                        ),
                      ),
                    ],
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

class _HeroNetworkImage extends StatelessWidget {
  final String url;

  const _HeroNetworkImage({required this.url});

  @override
  Widget build(BuildContext context) {
    return Image.network(
      url,
      key: ValueKey(url),
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      loadingBuilder: (_, child, progress) {
        if (progress == null) return child;
        return Container(
          color: placeholderBg(context).withValues(alpha: 0.36),
          child: Center(
            child: CircularProgressIndicator(
              strokeWidth: 2,
              value: progress.expectedTotalBytes != null
                  ? progress.cumulativeBytesLoaded /
                      progress.expectedTotalBytes!
                  : null,
            ),
          ),
        );
      },
      errorBuilder: (_, __, ___) => Container(
        color: placeholderBg(context),
        alignment: Alignment.center,
        child: Icon(
          Icons.broken_image_rounded,
          color: placeholderIcon(context),
        ),
      ),
    );
  }
}

class _HeroPickerHint extends StatelessWidget {
  const _HeroPickerHint();

  @override
  Widget build(BuildContext context) {
    return AppSurface(
      radius: AppRadius.md,
      padding: const EdgeInsets.all(AppGap.md),
      color: cardBg(context),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.visibility_off_outlined,
            color: hintColor(context),
            size: 18,
          ),
          const SizedBox(width: AppGap.sm),
          Expanded(
            child: Text(
              "NSFW 条目保存后仍按设置模糊显示。应用后也可以回到编辑页手动上传或输入 URL 替换。",
              style: AppText.caption.copyWith(
                color: hintColor(context),
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
