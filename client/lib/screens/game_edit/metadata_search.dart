part of '../game_edit_screen.dart';

class _MetadataSourceInfo {
  final String key;
  final String label;
  final String subtitle;
  final IconData icon;
  final Color color;
  final String? asset;

  const _MetadataSourceInfo({
    required this.key,
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.color,
    this.asset,
  });
}

_MetadataSourceInfo _metadataSourceInfo(String key, String fallbackLabel) {
  switch (key) {
    case "hikarinagi":
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "你和同好的ACGN社区",
        icon: Icons.auto_awesome_rounded,
        color: Colors.pink,
        asset: sourceIconAsset("hikarinagi"),
      );
    case "vndb_kana":
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "视觉小说信息的综合数据库",
        icon: Icons.menu_book_rounded,
        color: Colors.indigo,
        asset: sourceIconAsset("vndb_kana"),
      );
    case "bangumi":
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "让ACG生活更精彩",
        icon: Icons.forum_rounded,
        color: Colors.blue,
        asset: sourceIconAsset("bangumi"),
      );
    case "steam":
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "高质量的游戏平台",
        icon: Icons.sports_esports_rounded,
        color: Colors.teal,
        asset: sourceIconAsset("steam"),
      );
    case "nextmoe":
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "ACGN 数据，以此为准",
        icon: Icons.hub_rounded,
        color: Colors.deepPurple,
        asset: sourceIconAsset("nextmoe"),
      );
    default:
      return _MetadataSourceInfo(
        key: key,
        label: fallbackLabel,
        subtitle: "从该来源搜索并对比可写入的元数据字段。",
        icon: Icons.public_rounded,
        color: Colors.deepPurple,
      );
  }
}

class _MetadataSourceDialog extends StatelessWidget {
  final Map<String, String> sources;

  const _MetadataSourceDialog({required this.sources});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final width = MediaQuery.sizeOf(context).width > 540
        ? 500.0
        : MediaQuery.sizeOf(context).width - 32;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: SizedBox(
        width: width,
        child: AppSurface(
          radius: AppRadius.xl,
          blur: true,
          padding: EdgeInsets.zero,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
                child: Row(
                  children: [
                    _MetadataDialogIcon(
                      icon: Icons.travel_explore_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: AppGap.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text("选择元数据来源", style: AppText.headline),
                          const SizedBox(height: 4),
                          Text(
                            "从可用来源中选择一个，然后搜索游戏条目。",
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    AppStatusPill(
                      icon: Icons.hub_outlined,
                      label: "${sources.length} 个来源",
                      color: cs.primary,
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: (MediaQuery.sizeOf(context).height - 300)
                      .clamp(180.0, 620.0)
                      .toDouble(),
                ),
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  itemCount: sources.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(height: AppGap.sm),
                  itemBuilder: (context, index) {
                    final entry = sources.entries.elementAt(index);
                    final info = _metadataSourceInfo(entry.key, entry.value);
                    return _MetadataSourceTile(
                      info: info,
                      selected: false,
                      onTap: () => Navigator.pop<String>(context, entry.key),
                    );
                  },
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

class _MetadataSearchDialog extends StatefulWidget {
  final String sourceKey;
  final String sourceName;
  final String initialQuery;
  final Future<List<Map<String, dynamic>>> Function(String, Future<void>) onSearch;

  /// Optional preparation run after a result is picked. The dialog stays open
  /// with a progress state until it resolves, so the next step starts without
  /// a blank gap.
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> result, Future<void>)?
      onPick;

  const _MetadataSearchDialog({
    required this.sourceKey,
    required this.sourceName,
    required this.initialQuery,
    required this.onSearch,
    this.onPick,
  });

  @override
  State<_MetadataSearchDialog> createState() => _MetadataSearchDialogState();
}

class _MetadataSearchDialogState extends State<_MetadataSearchDialog> {
  final _abort = Completer<void>();
  late final TextEditingController _controller;
  List<Map<String, dynamic>> _results = const [];
  bool _loading = false;
  bool _preparing = false;
  bool _searched = false;
  String? _error;
  int _requestId = 0;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialQuery.trim());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller.text.trim().isEmpty) return;
      _search();
    });
  }

  @override
  void dispose() {
    if (!_abort.isCompleted) _abort.complete();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final query = _controller.text.trim();
    if (query.isEmpty) {
      setState(() {
        _searched = true;
        _loading = false;
        _results = const [];
        _error = "请输入搜索关键词";
      });
      return;
    }

    final requestId = ++_requestId;
    setState(() {
      _loading = true;
      _searched = true;
      _results = const [];
      _error = null;
    });

    try {
      final results = await widget.onSearch(query, _abort.future);
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _results = results;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _error = error is ApiResponseException ? error.message : '搜索失败，请稍后重试';
        _loading = false;
      });
    }
  }

  Future<void> _pick(Map<String, dynamic> result) async {
    final requestId = ++_requestId;
    final onPick = widget.onPick;
    if (onPick == null) {
      Navigator.pop<Object?>(context, result);
      return;
    }
    setState(() {
      _preparing = true;
      _error = null;
    });
    try {
      final prepared = await onPick(result, _abort.future);
      if (!mounted || requestId != _requestId) return;
      Navigator.pop<Object?>(context, prepared);
    } catch (error) {
      if (!mounted || requestId != _requestId) return;
      setState(() {
        _preparing = false;
        _error = error is ApiResponseException ? error.message : '读取作品详情失败，请重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = size.width > 680 ? 620.0 : size.width - 32;
    final height = size.height > 640 ? 560.0 : size.height - 32;
    final busy = _loading || _preparing;
    final statusLabel = _preparing
        ? "准备中"
        : _loading
            ? "搜索中"
            : _error != null
                ? "失败"
                : _results.isNotEmpty
                    ? "${_results.length} 项"
                    : widget.sourceName;
    final statusColor = _error != null
        ? cs.error
        : _results.isNotEmpty
            ? Colors.green
            : cs.primary;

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
                      icon: Icons.search_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: AppGap.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text("搜索 ${widget.sourceName}", style: AppText.headline),
                          const SizedBox(height: 4),
                          Text(
                            "输入名称或 ID，选择要导入的匹配条目。",
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    AppStatusPill(
                      icon: _preparing
                          ? Icons.cloud_download_rounded
                          : _loading
                              ? Icons.sync_rounded
                              : _error != null
                                  ? Icons.error_outline_rounded
                                  : Icons.manage_search_rounded,
                      label: statusLabel,
                      color: statusColor,
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 12),
                child: TextField(
                  controller: _controller,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  enabled: !busy,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: cardBg(context),
                    labelText: "名称或 ID",
                    hintText: "输入后回车搜索",
                    prefixIcon: const Icon(Icons.search_rounded),
                    suffixIcon: IconButton(
                      tooltip: "搜索",
                      icon: const Icon(Icons.arrow_forward_rounded),
                      onPressed: busy ? null : _search,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                    isDense: true,
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                  child: _buildBody(context),
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    AppActionButton(
                      icon: busy ? Icons.stop_circle_outlined : Icons.close_rounded,
                      label: busy ? '停止任务' : '取消',
                      color: hintColor(context),
                      onPressed: () {
                        ++_requestId;
                        if (!_abort.isCompleted) _abort.complete();
                        Navigator.pop(context);
                      },
                    ),
                    const SizedBox(width: AppGap.sm),
                    AppActionButton(
                      icon: Icons.swap_horiz_rounded,
                      label: "更换来源",
                      color: Colors.orange,
                      onPressed: busy
                          ? null
                          : () => Navigator.pop<Object?>(context, "retry"),
                    ),
                    const SizedBox(width: AppGap.sm),
                    AppActionButton(
                      icon: Icons.search_rounded,
                      label: "搜索",
                      filled: true,
                      busy: busy,
                      onPressed: busy ? null : _search,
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

  Widget _buildBody(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (_preparing) {
      return const _MetadataStateMessage(
        icon: Icons.cloud_download_rounded,
        title: "正在获取详情",
        message: "请稍候，正在读取该条目的封面与截图。",
        showProgress: true,
      );
    }
    if (_loading) {
      return const _MetadataStateMessage(
        icon: Icons.sync_rounded,
        title: "正在搜索",
        message: "请稍候，正在获取候选元数据。",
        showProgress: true,
      );
    }
    if (_error != null) {
      return _MetadataStateMessage(
        icon: Icons.error_outline_rounded,
        title: "搜索失败",
        message: _error!,
        color: cs.error,
        action: AppActionButton(
          icon: Icons.refresh_rounded,
          label: "重试搜索",
          filled: true,
          onPressed: _search,
        ),
      );
    }
    if (!_searched) {
      return _MetadataStateMessage(
        icon: Icons.travel_explore_rounded,
        title: "准备搜索",
        message: "确认关键词后开始搜索 ${widget.sourceName}。",
      );
    }
    if (_results.isEmpty) {
      return const _MetadataStateMessage(
        icon: Icons.search_off_rounded,
        title: "没有结果",
        message: "未找到匹配条目，请调整关键词后重试。",
      );
    }

    return ListView.separated(
      itemCount: _results.length,
      separatorBuilder: (_, __) => const SizedBox(height: AppGap.sm),
      itemBuilder: (context, index) => _MetadataResultTile(
        sourceKey: widget.sourceKey,
        sourceName: widget.sourceName,
        query: _controller.text.trim(),
        result: _results[index],
        onTap: () => _pick(_results[index]),
      ),
    );
  }
}

class _SourceIconBadge extends StatelessWidget {
  final _MetadataSourceInfo info;

  const _SourceIconBadge({required this.info});

  static const _size = 44.0;

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: _size,
      height: _size,
      decoration: BoxDecoration(
        color: info.color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Icon(info.icon, size: 22, color: info.color),
    );
    final asset = info.asset;
    if (asset == null) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Image.asset(
        asset,
        width: _size,
        height: _size,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => fallback,
      ),
    );
  }
}

class _MetadataSourceTile extends StatelessWidget {
  final _MetadataSourceInfo info;
  final bool selected;
  final VoidCallback onTap;

  const _MetadataSourceTile({
    required this.info,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? cs.primary.withValues(alpha: 0.12) : cardBg(context),
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: cardBorder(context)),
          ),
          child: Row(
            children: [
              _SourceIconBadge(info: info),
              const SizedBox(width: AppGap.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.label,
                      style: AppText.bodyMedium.copyWith(
                        color: cs.onSurface,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      info.subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodySmall.copyWith(
                        color: hintColor(context),
                        height: 1.3,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: hintColor(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetadataResultTile extends StatelessWidget {
  final String sourceKey;
  final String sourceName;
  final String query;
  final Map<String, dynamic> result;
  final VoidCallback onTap;

  const _MetadataResultTile({
    required this.sourceKey,
    required this.sourceName,
    required this.query,
    required this.result,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final title = _metadataText(result, const ["title", "name"]);
    final developer = _metadataText(result, const ["developer", "brand"]);
    final releaseDate = _metadataText(
      result,
      const ["release_date", "date", "released"],
    );
    final coverUrl = _metadataText(result, const ["cover_url", "image", "image_url"]);
    final description = _metadataText(result, const ["description", "summary"]);
    final sourceId = _metadataText(result, const ["source_id", "id"]);
    final tags = _metadataTagNames(result);
    final sourceInfo = _metadataSourceInfo(sourceKey, sourceName);
    final score = _metadataMatchScore(query, title);

    return Material(
      color: cardBg(context),
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: cardBorder(context)),
          ),
          child: Row(
            children: [
              _MetadataCoverThumb(url: coverUrl),
              const SizedBox(width: AppGap.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title.isEmpty ? "未命名条目" : title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.bodyMedium.copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        if (score != null) ...[
                          const SizedBox(width: AppGap.sm),
                          AppStatusPill(
                            icon: Icons.track_changes_rounded,
                            label: "$score%",
                            color: score >= 90 ? Colors.green : sourceInfo.color,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: AppGap.sm,
                      runSpacing: AppGap.xs,
                      children: [
                        _MetadataMiniPill(
                          icon: sourceInfo.icon,
                          label: sourceInfo.label,
                          color: sourceInfo.color,
                        ),
                        if (sourceId.isNotEmpty)
                          _MetadataMiniPill(
                            icon: Icons.tag_rounded,
                            label: sourceId,
                            color: sourceInfo.color,
                          ),
                        if (developer.isNotEmpty)
                          _MetadataMiniPill(
                            icon: Icons.business_rounded,
                            label: developer,
                          ),
                        if (releaseDate.isNotEmpty)
                          _MetadataMiniPill(
                            icon: Icons.event_rounded,
                            label: releaseDate,
                          ),
                      ],
                    ),
                    if (description.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        descriptionPreview(description, maxLength: 88),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.bodySmall.copyWith(
                          color: hintColor(context),
                          height: 1.35,
                        ),
                      ),
                    ],
                    if (tags.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: AppGap.xs,
                        runSpacing: AppGap.xs,
                        children: tags
                            .take(5)
                            .map(
                              (tag) => _MetadataMiniPill(
                                icon: Icons.local_offer_outlined,
                                label: tag,
                                color: sourceInfo.color,
                              ),
                            )
                            .toList(),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AppGap.sm),
              Icon(Icons.chevron_right_rounded, color: hintColor(context)),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetadataCoverThumb extends StatelessWidget {
  final String url;

  const _MetadataCoverThumb({required this.url});

  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: 58,
      height: 78,
      color: placeholderBg(context),
      alignment: Alignment.center,
      child: Icon(
        Icons.image_not_supported_outlined,
        color: placeholderIcon(context),
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.sm),
      child: url.isEmpty
          ? fallback
          : Image.network(
              url,
              key: ValueKey(url),
              width: 58,
              height: 78,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => fallback,
            ),
    );
  }
}

class _MetadataMiniPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;

  const _MetadataMiniPill({
    required this.icon,
    required this.label,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final baseColor = color ?? Theme.of(context).colorScheme.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: baseColor.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: baseColor),
          const SizedBox(width: 4),
          Text(
            label,
            style: AppText.caption.copyWith(
              color: baseColor,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetadataStateMessage extends StatelessWidget {
  final IconData icon;
  final String title;
  final String message;
  final Color? color;
  final Widget? action;
  final bool showProgress;

  const _MetadataStateMessage({
    required this.icon,
    required this.title,
    required this.message,
    this.color,
    this.action,
    this.showProgress = false,
  });

  @override
  Widget build(BuildContext context) {
    final base = color ?? Theme.of(context).colorScheme.primary;
    return Center(
      child: AppSurface(
        radius: AppRadius.lg,
        padding: const EdgeInsets.all(AppGap.lg),
        color: cardBg(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showProgress)
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.4, color: base),
              )
            else
              Icon(icon, size: 30, color: base),
            const SizedBox(height: AppGap.md),
            Text(
              title,
              style: AppText.title.copyWith(fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: AppGap.xs),
            Text(
              message,
              textAlign: TextAlign.center,
              style: AppText.bodySmall.copyWith(
                color: hintColor(context),
                height: 1.35,
              ),
            ),
            if (action != null) ...[
              const SizedBox(height: AppGap.md),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

class _MetadataDialogIcon extends StatelessWidget {
  final IconData icon;
  final Color color;

  const _MetadataDialogIcon({
    required this.icon,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: Icon(icon, color: color, size: 21),
    );
  }
}

String _metadataText(Map<String, dynamic> result, List<String> keys) {
  for (final key in keys) {
    final value = result[key];
    if (value == null) continue;
    final text = value.toString().trim();
    if (text.isNotEmpty) return text;
  }
  return "";
}

List<String> _metadataTagNames(Map<String, dynamic> result) {
  final tags = result["tags"];
  if (tags is! List) return const [];
  return _normalizeTagNames(
    tags.map((tag) {
      if (tag is String) return tag;
      if (tag is Map) return tag["name"]?.toString() ?? "";
      return "";
    }),
  );
}

List<String> _normalizeTagNames(Iterable<String> names) {
  final result = <String>[];
  final seen = <String>{};
  for (final rawName in names) {
    final name = rawName.trim();
    final key = name.toLowerCase();
    if (name.isEmpty || seen.contains(key)) continue;
    seen.add(key);
    result.add(name);
  }
  return result;
}

List<String> _metadataNewTags(
  Iterable<String> currentTags,
  Iterable<String> incomingTags,
) {
  final currentKeys = currentTags
      .map((tag) => tag.trim().toLowerCase())
      .where((tag) => tag.isNotEmpty)
      .toSet();
  return _normalizeTagNames(
    incomingTags.where(
      (tag) => !currentKeys.contains(tag.trim().toLowerCase()),
    ),
  );
}

bool _metadataTagsEqual(
  Iterable<String> currentTags,
  Iterable<String> incomingTags,
) {
  final current = _normalizeTagNames(currentTags)
      .map((tag) => tag.toLowerCase())
      .toSet();
  final incoming = _normalizeTagNames(incomingTags)
      .map((tag) => tag.toLowerCase())
      .toSet();
  if (current.length != incoming.length) return false;
  for (final tag in current) {
    if (!incoming.contains(tag)) return false;
  }
  return true;
}

/// Platform anchors returned by aggregated sources, keyed by source token.
Map<String, String> _metadataExternalIds(Map<String, dynamic> result) {
  final raw = result["external_ids"];
  if (raw is! Map) return const {};
  final ids = <String, String>{};
  raw.forEach((key, value) {
    final id = value?.toString().trim() ?? "";
    if (id.isNotEmpty) ids[key.toString()] = id;
  });
  return ids;
}

String? _metadataSourceIdLabel(String sourceKey) {
  switch (sourceKey) {
    case "vndb_kana":
    case "vndb":
      return "VNDB ID";
    case "bangumi":
      return "Bangumi ID";
    case "steam":
      return "Steam ID";
    case "hikarinagi":
      return "Hikarinagi ID";
    case "nextmoe":
      return "NextMoe ID";
    default:
      return null;
  }
}

int? _metadataMatchScore(String query, String title) {
  final normalizedQuery = _normalizeMetadataSearchKeyNumbers(
    _metadataSearchKey(query),
  );
  final normalizedTitle = _normalizeMetadataSearchKeyNumbers(
    _metadataSearchKey(title),
  );
  if (normalizedQuery.isEmpty || normalizedTitle.isEmpty) return null;

  final queryNumbers = _metadataNumberGroups(normalizedQuery);
  final titleNumbers = _metadataNumberGroups(normalizedTitle);
  if (queryNumbers.isNotEmpty &&
      titleNumbers.isNotEmpty &&
      !_sameStringList(queryNumbers, titleNumbers)) {
    return 0;
  }

  var score = 0;
  if (normalizedQuery == normalizedTitle) {
    score = 100;
  } else if (normalizedTitle.startsWith(normalizedQuery) ||
      normalizedQuery.startsWith(normalizedTitle)) {
    score = 92;
  } else if (normalizedTitle.contains(normalizedQuery) ||
      normalizedQuery.contains(normalizedTitle)) {
    score = 88;
  } else {
    final titleRunes = normalizedTitle.runes.toSet();
    var overlap = 0;
    for (final rune in normalizedQuery.runes) {
      if (titleRunes.contains(rune)) overlap += 1;
    }
    score = (overlap / math.max(1, normalizedQuery.runes.length) * 82).round();
  }

  if (queryNumbers.isNotEmpty && titleNumbers.isEmpty) {
    score = math.min(score, 62);
  } else if (titleNumbers.isNotEmpty && queryNumbers.isEmpty) {
    score = math.min(score, 66);
  }
  return math.max(0, math.min(100, score));
}

String _metadataSearchKey(String text) {
  final buffer = StringBuffer();
  for (final rune in text.toLowerCase().runes) {
    final isDigit = rune >= 0x30 && rune <= 0x39;
    final isFullWidthDigit = rune >= 0xff10 && rune <= 0xff19;
    final isAsciiLetter = rune >= 0x61 && rune <= 0x7a;
    final isHiragana = rune >= 0x3040 && rune <= 0x309f;
    final isKatakana = rune >= 0x30a0 && rune <= 0x30ff;
    final isCjk = rune >= 0x3400 && rune <= 0x9fff;
    if (isDigit || isAsciiLetter || isHiragana || isKatakana || isCjk) {
      buffer.writeCharCode(rune);
    } else if (isFullWidthDigit) {
      buffer.writeCharCode(0x30 + rune - 0xff10);
    }
  }
  return buffer.toString();
}

List<String> _metadataNumberGroups(String normalized) {
  return RegExp(r'\d+')
      .allMatches(normalized)
      .map((match) => _normalizeNumberGroup(match.group(0) ?? ""))
      .where((value) => value.isNotEmpty)
      .toList();
}

String _normalizeMetadataSearchKeyNumbers(String value) {
  return value.replaceAllMapped(
    RegExp(r'\d+'),
    (match) => _normalizeNumberGroup(match.group(0) ?? ""),
  );
}

String _normalizeNumberGroup(String value) {
  final normalized = value.replaceFirst(RegExp(r'^0+'), "");
  return normalized.isEmpty ? "0" : normalized;
}

bool _sameStringList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i += 1) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
