part of '../game_edit_screen.dart';

class _MetadataApplyImage {
  final String key;
  final String title;
  final String currentLabel;
  final String sourceLabel;
  final String currentUrl;
  final String sourceUrl;
  final Map<String, String>? currentHeaders;
  final double aspectRatio;
  final IconData icon;

  const _MetadataApplyImage({
    required this.key,
    required this.title,
    required this.currentLabel,
    required this.sourceLabel,
    required this.currentUrl,
    required this.sourceUrl,
    this.currentHeaders,
    required this.aspectRatio,
    required this.icon,
  });
}

class _MetadataApplyDialog extends StatefulWidget {
  final String sourceName;
  final Map<String, String> currentFields;
  final Map<String, String> incomingFields;
  final List<String> currentTags;
  final List<String> incomingTags;
  final Map<String, bool> initialSelection;
  final List<_MetadataApplyImage> imageComparisons;

  const _MetadataApplyDialog({
    required this.sourceName,
    required this.currentFields,
    required this.incomingFields,
    required this.currentTags,
    required this.incomingTags,
    required this.initialSelection,
    required this.imageComparisons,
  });

  @override
  State<_MetadataApplyDialog> createState() => _MetadataApplyDialogState();
}

class _MetadataApplyDialogState extends State<_MetadataApplyDialog> {
  late final Map<String, bool> _selection;

  @override
  void initState() {
    super.initState();
    _selection = Map<String, bool>.from(widget.initialSelection);
  }

  int get _selectedCount => _selection.values.where((value) => value).length;

  List<String> get _addedTags =>
      _metadataNewTags(widget.currentTags, widget.incomingTags);

  List<String> get _removedTags =>
      _metadataNewTags(widget.incomingTags, widget.currentTags);

  bool get _tagsHaveDiff =>
      !_metadataTagsEqual(widget.currentTags, widget.incomingTags);

  bool get _hasChanges {
    for (final key in widget.currentFields.keys) {
      if (_fieldHasDiff(key)) return true;
    }
    return _tagsHaveDiff || widget.imageComparisons.isNotEmpty;
  }

  bool _fieldHasDiff(String key) {
    final current = widget.currentFields[key] ?? "";
    final incoming = widget.incomingFields[key] ?? "";
    return incoming.isNotEmpty && incoming != current;
  }

  void _setSelected(String key, bool value) {
    setState(() => _selection[key] = value);
  }

  Future<void> _showFullDescription(String title, String text) {
    final compact = MediaQuery.sizeOf(context).width < 640;
    if (compact) {
      return showModalBottomSheet<void>(
        context: context,
        sheetAnimationStyle: AppMotion.sheet(context),
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => _MetadataDescriptionSheet(
          title: title,
          description: text,
        ),
      );
    }
    return showAppDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: SizedBox(
          width: 620,
          height: 540,
          child: _MetadataDescriptionSurface(
            title: title,
            description: text,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = size.width > 980 ? 920.0 : size.width - 32;
    final height = size.height > 760 ? 700.0 : size.height - 32;
    final selectedCount = _selectedCount;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: SizedBox(
        width: width,
        height: height,
        child: AppSurface(
          radius: AppRadius.xl,
          blur: true,
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
                child: Row(
                  children: [
                    _MetadataDialogIcon(
                      icon: Icons.rule_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: AppGap.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "应用 ${widget.sourceName} 元数据",
                            style: AppText.headline,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            "对比当前字段和来源字段，勾选要写入编辑表单的项目。",
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    AppStatusPill(
                      icon: selectedCount > 0
                          ? Icons.check_circle_rounded
                          : Icons.info_outline_rounded,
                      label: selectedCount > 0
                          ? "已选 $selectedCount 项"
                          : _hasChanges
                              ? "未选择"
                              : "无变更",
                      color: selectedCount > 0
                          ? Colors.green
                          : _hasChanges
                              ? cs.primary
                              : hintColor(context),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    if (!_hasChanges) ...[
                      const _MetadataStateMessage(
                        icon: Icons.check_circle_outline_rounded,
                        title: "没有可应用的变更",
                        message: "来源字段与当前编辑内容一致，或来源未提供可写入内容。",
                      ),
                      const SizedBox(height: AppGap.md),
                    ],
                    ...widget.currentFields.keys.map(
                      (key) => _MetadataApplyFieldRow(
                        field: key,
                        currentValue: widget.currentFields[key] ?? "",
                        sourceValue: widget.incomingFields[key] ?? "",
                        sourceName: widget.sourceName,
                        selected: _selection[key] ?? false,
                        enabled: _fieldHasDiff(key),
                        onChanged: (value) => _setSelected(key, value),
                        onShowDescription: _showFullDescription,
                      ),
                    ),
                    if (widget.currentTags.isNotEmpty ||
                        widget.incomingTags.isNotEmpty) ...[
                      _MetadataTagDiffCard(
                        sourceName: widget.sourceName,
                        currentTags: widget.currentTags,
                        incomingTags: widget.incomingTags,
                        addedTags: _addedTags,
                        removedTags: _removedTags,
                        selected: _selection["标签"] ?? false,
                        onChanged: (value) => _setSelected("标签", value),
                      ),
                    ],
                    if (widget.imageComparisons.isNotEmpty) ...[
                      const SizedBox(height: AppGap.sm),
                      Text(
                        "图片资源",
                        style: AppText.section.copyWith(
                          color: sectionTextColor(context),
                        ),
                      ),
                      const SizedBox(height: AppGap.md),
                      ...widget.imageComparisons.map(
                        (image) => _MetadataApplyImageCard(
                          comparison: image,
                          selected: _selection[image.key] ?? false,
                          onChanged: (value) => _setSelected(image.key, value),
                        ),
                      ),
                    ],
                  ],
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
                      label: "取消",
                      color: hintColor(context),
                      onPressed: () => Navigator.pop(context),
                    ),
                    const SizedBox(width: AppGap.sm),
                    AppActionButton(
                      icon: Icons.check_rounded,
                      label: "应用所选",
                      filled: true,
                      onPressed: selectedCount == 0
                          ? null
                          : () => Navigator.pop<Map<String, bool>>(
                                context,
                                Map<String, bool>.from(_selection),
                              ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetadataTagDiffCard extends StatelessWidget {
  final String sourceName;
  final List<String> currentTags;
  final List<String> incomingTags;
  final List<String> addedTags;
  final List<String> removedTags;
  final bool selected;
  final ValueChanged<bool> onChanged;

  const _MetadataTagDiffCard({
    required this.sourceName,
    required this.currentTags,
    required this.incomingTags,
    required this.addedTags,
    required this.removedTags,
    required this.selected,
    required this.onChanged,
  });

  bool get _enabled => addedTags.isNotEmpty || removedTags.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: AppGap.md),
      padding: const EdgeInsets.all(AppGap.md),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(
          color: _enabled
              ? Colors.green.withValues(alpha: 0.25)
              : cardBorder(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.local_offer_outlined, size: 20, color: cs.primary),
              const SizedBox(width: AppGap.sm),
              Expanded(
                child: Text(
                  "标签",
                  style: AppText.bodyMedium.copyWith(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              AppStatusPill(
                icon: _enabled
                    ? Icons.swap_horiz_rounded
                    : Icons.check_circle_outline_rounded,
                label: _enabled
                    ? incomingTags.isEmpty
                        ? "清空标签"
                        : "替换为 ${incomingTags.length} 个"
                    : "无变更",
                color: _enabled ? Colors.green : hintColor(context),
              ),
              const SizedBox(width: AppGap.sm),
              _MetadataApplyCheckbox(
                label: "应用",
                value: selected,
                enabled: _enabled,
                onChanged: onChanged,
              ),
            ],
          ),
          const SizedBox(height: AppGap.md),
          LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 720;
              final groups = [
                _MetadataTagGroup(
                  title: "当前标签",
                  tags: currentTags,
                  emptyText: "当前没有标签",
                  color: hintColor(context),
                ),
                _MetadataTagGroup(
                  title: "$sourceName 标签",
                  tags: incomingTags,
                  emptyText: "来源未提供标签",
                  color: cs.primary,
                ),
                _MetadataTagGroup(
                  title: "将新增",
                  tags: addedTags,
                  emptyText: "没有需要新增的标签",
                  color: Colors.green,
                  highlighted: true,
                ),
                _MetadataTagGroup(
                  title: "将移除",
                  tags: removedTags,
                  emptyText: "没有需要移除的标签",
                  color: Colors.red,
                  highlighted: true,
                ),
              ];
              if (compact) {
                return Column(
                  children: groups
                      .map(
                        (group) => Padding(
                          padding: const EdgeInsets.only(bottom: AppGap.sm),
                          child: group,
                        ),
                      )
                      .toList(),
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < groups.length; i++) ...[
                    Expanded(child: groups[i]),
                    if (i != groups.length - 1)
                      const SizedBox(width: AppGap.sm),
                  ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _MetadataTagGroup extends StatelessWidget {
  final String title;
  final List<String> tags;
  final String emptyText;
  final Color color;
  final bool highlighted;

  const _MetadataTagGroup({
    required this.title,
    required this.tags,
    required this.emptyText,
    required this.color,
    this.highlighted = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppGap.md),
      decoration: BoxDecoration(
        color: highlighted
            ? color.withValues(alpha: 0.06)
            : Theme.of(context)
                .colorScheme
                .surfaceContainerHighest
                .withValues(alpha: 0.32),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color:
              highlighted ? color.withValues(alpha: 0.18) : cardBorder(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: AppText.caption.copyWith(
              color: highlighted ? color : hintColor(context),
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: AppGap.sm),
          if (tags.isEmpty)
            Text(
              emptyText,
              style: AppText.bodySmall.copyWith(color: hintColor(context)),
            )
          else
            Wrap(
              spacing: AppGap.xs,
              runSpacing: AppGap.xs,
              children: tags
                  .map(
                    (tag) => _MetadataMiniPill(
                      icon: Icons.local_offer_outlined,
                      label: tag,
                      color: highlighted ? color : hintColor(context),
                    ),
                  )
                  .toList(),
            ),
        ],
      ),
    );
  }
}

class _MetadataApplyFieldRow extends StatelessWidget {
  final String field;
  final String currentValue;
  final String sourceValue;
  final String sourceName;
  final bool selected;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final void Function(String title, String text) onShowDescription;

  const _MetadataApplyFieldRow({
    required this.field,
    required this.currentValue,
    required this.sourceValue,
    required this.sourceName,
    required this.selected,
    required this.enabled,
    required this.onChanged,
    required this.onShowDescription,
  });

  bool get _isDescription => field == "简介";

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: AppGap.md),
      padding: const EdgeInsets.all(AppGap.md),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(
          color: enabled
              ? Colors.green.withValues(alpha: 0.25)
              : cardBorder(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  field,
                  style: AppText.bodyMedium.copyWith(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              AppStatusPill(
                icon: enabled
                    ? Icons.compare_arrows_rounded
                    : Icons.check_circle_outline_rounded,
                label: enabled ? "有变更" : "一致",
                color: enabled ? Colors.green : hintColor(context),
              ),
              const SizedBox(width: AppGap.sm),
              _MetadataApplyCheckbox(
                label: "应用",
                value: selected,
                enabled: enabled,
                onChanged: onChanged,
              ),
            ],
          ),
          const SizedBox(height: AppGap.md),
          _MetadataComparePanels(
            current: _MetadataTextPanel(
              label: "当前",
              text: currentValue,
              emptyText: "(空)",
              isDescription: _isDescription,
              onShowFull: currentValue.trim().isEmpty
                  ? null
                  : () => onShowDescription("当前简介", currentValue),
            ),
            source: _MetadataTextPanel(
              label: sourceName,
              text: sourceValue,
              emptyText: "(来源未提供)",
              isDescription: _isDescription,
              highlighted: enabled,
              onShowFull: sourceValue.trim().isEmpty
                  ? null
                  : () => onShowDescription("$sourceName 简介", sourceValue),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetadataApplyImageCard extends StatelessWidget {
  final _MetadataApplyImage comparison;
  final bool selected;
  final ValueChanged<bool> onChanged;

  const _MetadataApplyImageCard({
    required this.comparison,
    required this.selected,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: AppGap.md),
      padding: const EdgeInsets.all(AppGap.md),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(AppRadius.lg),
        border: Border.all(color: Colors.green.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(comparison.icon, size: 20, color: cs.primary),
              const SizedBox(width: AppGap.sm),
              Expanded(
                child: Text(
                  comparison.title,
                  style: AppText.bodyMedium.copyWith(
                    color: cs.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const AppStatusPill(
                icon: Icons.compare_arrows_rounded,
                label: "有变更",
                color: Colors.green,
              ),
              const SizedBox(width: AppGap.sm),
              _MetadataApplyCheckbox(
                label: "应用",
                value: selected,
                enabled: true,
                onChanged: onChanged,
              ),
            ],
          ),
          const SizedBox(height: AppGap.md),
          _MetadataComparePanels(
            current: _MetadataImagePanel(
              label: comparison.currentLabel,
              url: comparison.currentUrl,
              headers: comparison.currentHeaders,
              aspectRatio: comparison.aspectRatio,
            ),
            source: _MetadataImagePanel(
              label: comparison.sourceLabel,
              url: comparison.sourceUrl,
              headers: null,
              aspectRatio: comparison.aspectRatio,
              highlighted: true,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetadataComparePanels extends StatelessWidget {
  final Widget current;
  final Widget source;

  const _MetadataComparePanels({
    required this.current,
    required this.source,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 560;
        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              current,
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppGap.sm),
                child: Icon(
                  Icons.arrow_downward_rounded,
                  color: Colors.green.withValues(alpha: 0.8),
                ),
              ),
              source,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: current),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 36, 12, 0),
              child: Icon(
                Icons.arrow_forward_rounded,
                color: Colors.green.withValues(alpha: 0.8),
              ),
            ),
            Expanded(child: source),
          ],
        );
      },
    );
  }
}

class _MetadataTextPanel extends StatelessWidget {
  final String label;
  final String text;
  final String emptyText;
  final bool isDescription;
  final bool highlighted;
  final VoidCallback? onShowFull;

  const _MetadataTextPanel({
    required this.label,
    required this.text,
    required this.emptyText,
    required this.isDescription,
    this.highlighted = false,
    this.onShowFull,
  });

  @override
  Widget build(BuildContext context) {
    final value = text.trim().isEmpty ? emptyText : text.trim();
    final preview = isDescription
        ? descriptionPreview(value, maxLength: 120)
        : value;
    final baseColor = highlighted ? Colors.green : hintColor(context);
    return Container(
      padding: const EdgeInsets.all(AppGap.md),
      decoration: BoxDecoration(
        color: highlighted
            ? Colors.green.withValues(alpha: 0.06)
            : Theme.of(context)
                .colorScheme
                .surfaceContainerHighest
                .withValues(alpha: 0.32),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: highlighted
              ? Colors.green.withValues(alpha: 0.18)
              : cardBorder(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: AppText.caption.copyWith(
              color: baseColor,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: AppGap.sm),
          Text(
            preview,
            maxLines: isDescription ? 4 : 3,
            overflow: TextOverflow.ellipsis,
            style: AppText.bodySmall.copyWith(
              color: highlighted
                  ? Colors.green
                  : Theme.of(context).colorScheme.onSurface,
              height: 1.4,
            ),
          ),
          if (isDescription && onShowFull != null) ...[
            const SizedBox(height: AppGap.sm),
            Align(
              alignment: Alignment.centerLeft,
              child: AppActionButton(
                icon: Icons.open_in_full_rounded,
                label: "查看完整简介",
                onPressed: onShowFull,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MetadataImagePanel extends StatelessWidget {
  final String label;
  final String url;
  final Map<String, String>? headers;
  final double aspectRatio;
  final bool highlighted;

  const _MetadataImagePanel({
    required this.label,
    required this.url,
    required this.headers,
    required this.aspectRatio,
    this.highlighted = false,
  });

  @override
  Widget build(BuildContext context) {
    final baseColor = highlighted ? Colors.green : hintColor(context);
    return Container(
      padding: const EdgeInsets.all(AppGap.sm),
      decoration: BoxDecoration(
        color: highlighted
            ? Colors.green.withValues(alpha: 0.06)
            : Theme.of(context)
                .colorScheme
                .surfaceContainerHighest
                .withValues(alpha: 0.32),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: highlighted
              ? Colors.green.withValues(alpha: 0.18)
              : cardBorder(context),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: AppText.caption.copyWith(
              color: baseColor,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: AppGap.sm),
          AspectRatio(
            aspectRatio: aspectRatio,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              child: url.isEmpty
                  ? _MetadataImagePlaceholder(aspectRatio: aspectRatio)
                  : Image.network(
                      url,
                      headers: headers,
                      fit: BoxFit.cover,
                      loadingBuilder: (_, child, progress) {
                        if (progress == null) return child;
                        return Container(
                          color: placeholderBg(context),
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
                      errorBuilder: (_, __, ___) =>
                          _MetadataImagePlaceholder(aspectRatio: aspectRatio),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetadataImagePlaceholder extends StatelessWidget {
  final double aspectRatio;

  const _MetadataImagePlaceholder({required this.aspectRatio});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: placeholderBg(context),
      alignment: Alignment.center,
      child: Icon(
        Icons.image_not_supported_outlined,
        color: placeholderIcon(context),
        size: aspectRatio > 1 ? 34 : 28,
      ),
    );
  }
}

class _MetadataApplyCheckbox extends StatelessWidget {
  final String label;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  const _MetadataApplyCheckbox({
    required this.label,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final color = enabled ? Theme.of(context).colorScheme.primary : hintColor(context);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: enabled ? () => onChanged(!value) : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 22,
              height: 22,
              child: Checkbox(
                value: enabled ? value : false,
                onChanged: enabled ? (checked) => onChanged(checked ?? false) : null,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(5),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: AppText.bodySmall.copyWith(
                color: color,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MetadataDescriptionSheet extends StatelessWidget {
  final String title;
  final String description;

  const _MetadataDescriptionSheet({
    required this.title,
    required this.description,
  });

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height * 0.82;
    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: SizedBox(
          height: height,
          child: _MetadataDescriptionSurface(
            title: title,
            description: description,
            sheet: true,
          ),
        ),
      ),
    );
  }
}

class _MetadataDescriptionSurface extends StatelessWidget {
  final String title;
  final String description;
  final bool sheet;

  const _MetadataDescriptionSurface({
    required this.title,
    required this.description,
    this.sheet = false,
  });

  @override
  Widget build(BuildContext context) {
    final radius = sheet ? 28.0 : AppRadius.xl;
    return AppSurface(
      radius: radius,
      blur: true,
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: sheet
            ? const BorderRadius.vertical(top: Radius.circular(28))
            : BorderRadius.circular(AppRadius.xl),
        child: Column(
          children: [
            if (sheet) ...[
              const SizedBox(height: AppGap.sm),
              Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
              child: Row(
                children: [
                  _MetadataDialogIcon(
                    icon: Icons.description_outlined,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  const SizedBox(width: AppGap.md),
                  Expanded(
                    child: Text(
                      title,
                      style: AppText.title.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  AppActionButton(
                    icon: Icons.close_rounded,
                    label: "关闭",
                    color: hintColor(context),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: cardBorder(context)),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: GameDescription(
                  description: description,
                  emptyText: "(空)",
                  style: AppText.body.copyWith(height: 1.65),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
