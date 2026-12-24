part of '../game_edit_screen.dart';

extension _EditorFields on _GameEditScreenState {
  Widget _lockedBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(Icons.lock_rounded, size: 18, color: Colors.amber[700]),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              "元数据已锁定，解锁后才能编辑元数据、封面、标签与版本信息。",
              style: AppText.bodySmall.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
    );
  }

  Widget _readonlyField(
    String label,
    String value, {
    IconData? icon,
    VoidCallback? onDelete,
    String? deleteTooltip,
    bool muted = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Icon(icon, size: 18, color: hintColor(context)),
            ),
            const SizedBox(width: 8),
          ],
          SizedBox(
            width: 80,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                label,
                style: TextStyle(color: subTextColor(context), fontSize: 14),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                value,
                style: TextStyle(
                  fontSize: 15,
                  color: muted ? hintColor(context) : null,
                ),
              ),
            ),
          ),
          if (onDelete != null)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: IconButton(
                icon: const Icon(Icons.delete_outline, size: 20),
                color: hintColor(context),
                tooltip: deleteTooltip ?? "清除",
                onPressed: onDelete,
                visualDensity: VisualDensity.compact,
              ),
            ),
        ],
      ),
    );
  }

  Widget _field(
    String label,
    TextEditingController ctrl, {
    int maxLines = 1,
    IconData? icon,
    String? sourceId,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Icon(icon, size: 18, color: hintColor(context)),
            ),
            const SizedBox(width: 8),
          ],
          SizedBox(
            width: 80,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                label,
                style: TextStyle(color: subTextColor(context), fontSize: 14),
              ),
            ),
          ),
          Expanded(
            child: TextField(
              controller: ctrl,
              maxLines: maxLines,
              enabled: !_locked,
              decoration: _dec(
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
              ),
              style: const TextStyle(fontSize: 15),
            ),
          ),
          if (sourceId != null && sourceId.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10, left: 6),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.green.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: Colors.green.withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.check_circle,
                      size: 10,
                      color: Colors.green[300],
                    ),
                    const SizedBox(width: 4),
                    Text(
                      sourceId,
                      style: AppText.caption.copyWith(
                        color: Colors.green[300],
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _section(String t, [IconData? icon]) => Padding(
        padding: const EdgeInsets.only(bottom: 8, top: 4),
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 18, color: sectionIconColor(context)),
              const SizedBox(width: 6),
            ],
            Text(
              t,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: sectionTextColor(context),
              ),
            ),
          ],
        ),
      );

  Widget _tagEditorContent() {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle(
          icon: Icons.local_offer_outlined,
          title: "标签",
          subtitle: "用于筛选和详情页展示，可手动新增、改名或删除",
          trailing: AppStatusPill(
            icon: Icons.sell_outlined,
            label: "${_tagNames.length} 个",
            color: cs.primary,
          ),
        ),
        const SizedBox(height: AppGap.md),
        if (_tagNames.isEmpty)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.36),
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(color: cardBorder(context)),
            ),
            child: Text(
              "暂无标签，点击下方按钮添加。",
              style: AppText.bodySmall.copyWith(color: hintColor(context)),
            ),
          )
        else
          Wrap(
            spacing: AppGap.sm,
            runSpacing: AppGap.sm,
            children: _tagNames.asMap().entries.map((entry) {
              return _tagEditorChip(entry.key, entry.value);
            }).toList(),
          ),
        const SizedBox(height: AppGap.md),
        Wrap(
          spacing: AppGap.sm,
          runSpacing: AppGap.sm,
          children: [
            FilledButton.tonalIcon(
              onPressed: _locked ? null : _showAddTagDialog,
              icon: const Icon(Icons.add_rounded),
              label: const Text("新增标签"),
            ),
            if (_tagNames.isNotEmpty)
              OutlinedButton.icon(
                onPressed: _locked ? null : _clearTags,
                icon: const Icon(Icons.clear_all_rounded),
                label: const Text("清空标签"),
              ),
          ],
        ),
      ],
    );
  }

  Widget _tagEditorChip(int index, String tag) {
    final cs = Theme.of(context).colorScheme;
    return InputChip(
      label: Text(tag),
      avatar: Icon(Icons.local_offer_outlined, size: 16, color: cs.primary),
      tooltip: "点击编辑标签",
      onPressed: _locked ? null : () => _showEditTagDialog(index),
      onDeleted: _locked ? null : () => _removeTagAt(index),
      deleteIcon: const Icon(Icons.close_rounded, size: 16),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      labelStyle: AppText.bodySmall.copyWith(fontWeight: FontWeight.w700),
      backgroundColor: cs.primary.withValues(alpha: 0.08),
      side: BorderSide(color: cs.primary.withValues(alpha: 0.22)),
    );
  }

  Widget _desktopTagPanel() => _desktopPanel(child: _tagEditorContent());

  Widget _mobileTagPanel() => _mobilePanel(child: _tagEditorContent());

  Widget _hintCard(String text) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: cardBg(context),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cardBorder(context)),
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: hintColor(context)),
            const SizedBox(width: 8),
            Text(
              text,
              style: AppText.bodyMedium.copyWith(color: hintColor(context)),
            ),
          ],
        ),
      );

  Widget _editCompletenessCard() {
    final score = _editCompleteness();
    final missing = _editMissingLabels();
    final color = score >= 80
        ? Colors.green
        : score >= 55
            ? Colors.orange
            : Colors.red;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: 0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.fact_check_outlined, size: 20, color: color),
              const SizedBox(width: AppGap.sm),
              Expanded(
                child: Text(
                  "资料完整度",
                  style: AppText.bodyMedium.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Text(
                "$score%",
                style: AppText.title.copyWith(
                  color: color,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppGap.sm),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: score / 100,
              minHeight: 7,
              backgroundColor: cardBorder(context).withValues(alpha: 0.45),
              color: color,
            ),
          ),
          if (missing.isNotEmpty) ...[
            const SizedBox(height: AppGap.md),
            Wrap(
              spacing: AppGap.sm,
              runSpacing: AppGap.sm,
              children: missing
                  .map(
                    (label) => Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.orange.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: Colors.orange.withValues(alpha: 0.22),
                        ),
                      ),
                      child: Text(
                        label,
                        style: AppText.caption.copyWith(
                          color: Colors.orange,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  )
                  .toList(),
            ),
          ],
        ],
      ),
    );
  }

  int _editCompleteness() {
    final checks = <bool>[
      _coverPath?.isNotEmpty == true || _pendingCoverFilePath != null,
      _bgUrl.text.trim().isNotEmpty || _pendingBgFilePath != null,
      _desc.text.trim().isNotEmpty,
      _dev.text.trim().isNotEmpty,
      _date.text.trim().isNotEmpty,
      _versions.isNotEmpty,
      _vndb.text.trim().isNotEmpty ||
          _steam.text.trim().isNotEmpty ||
          _bgm.text.trim().isNotEmpty ||
          _hikarinagi.text.trim().isNotEmpty ||
          _nextmoe.text.trim().isNotEmpty,
    ];
    return ((checks.where((value) => value).length / checks.length) * 100)
        .round();
  }

  List<String> _editMissingLabels() {
    final missing = <String>[];
    if (_coverPath?.isNotEmpty != true && _pendingCoverFilePath == null) {
      missing.add("封面");
    }
    if (_bgUrl.text.trim().isEmpty && _pendingBgFilePath == null) {
      missing.add("背景");
    }
    if (_desc.text.trim().isEmpty) missing.add("简介");
    if (_dev.text.trim().isEmpty) missing.add("开发商");
    if (_date.text.trim().isEmpty) missing.add("发售日");
    if (_versions.isEmpty) missing.add("版本");
    if (_vndb.text.trim().isEmpty &&
        _steam.text.trim().isEmpty &&
        _bgm.text.trim().isEmpty &&
        _hikarinagi.text.trim().isEmpty &&
        _nextmoe.text.trim().isEmpty) {
      missing.add("来源ID");
    }
    return missing;
  }

  Color _platformColor(String platform) {
    switch (platform.toLowerCase()) {
      case "pc":
        return Colors.blue;
      case "安卓直装":
        return Colors.green;
      case "手机模拟器":
        return Colors.purple;
      case "ios":
        return Colors.teal;
      case "未分类":
        return Colors.blueGrey;
    }
    const palette = [
      Colors.indigo,
      Colors.pink,
      Colors.brown,
      Colors.cyan,
      Colors.deepOrange,
      Colors.lightBlue,
    ];
    final seed = platform.codeUnits.fold<int>(0, (sum, unit) => sum + unit);
    return palette[seed % palette.length];
  }

  Widget _divider() =>
      Divider(height: 1, thickness: 0.5, color: cardBorder(context));

  Widget _coverPreview({required bool hasCover, double width = 210}) {
    final radius = BorderRadius.circular(width < 100 ? 10 : 16);
    return Container(
      width: width,
      height: width * 1.4,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: cardBorder(context)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: width < 100 ? 0.10 : 0.18),
            blurRadius: width < 100 ? 12 : 22,
            offset: Offset(0, width < 100 ? 6 : 12),
          ),
        ],
      ),
      child: NsfwImage(
        isNsfw: _isNsfw,
        child: ClipRRect(
          borderRadius: radius,
          child: _pendingCoverFilePath != null
              ? Image.file(
                  File(_pendingCoverFilePath!),
                  key: ValueKey("pending_cover_$_pendingCoverFilePath"),
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => _coverPlaceholder(),
                )
              : hasCover
                  ? Image.network(
                      "$_baseUrl/api/files/covers$_coverPath?v=$_coverVersion",
                      key: ValueKey("cover_$_coverVersion"),
                      headers: mediaHeadersFor(_baseUrl),
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => _coverPlaceholder(),
                    )
                  : _coverPlaceholder(),
        ),
      ),
    );
  }

  Widget _nsfwControls() => Material(
        type: MaterialType.transparency,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              secondary: const Icon(Icons.visibility_off_outlined),
              title: const Text("NSFW 内容"),
              subtitle: const Text("启用后封面和背景默认模糊"),
              value: _isNsfw,
              onChanged: _locked
                  ? null
                  : (value) => _update(() {
                        _isNsfw = value;
                        _nsfwManual = true;
                        _nsfwDirty = true;
                        _nsfwPolicyDirty = true;
                      }),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text("允许智能体自动标记"),
              subtitle: const Text("需同时开启智能体图片 NSFW 检测；关闭后保留手动设置。"),
              value: !_nsfwManual,
              onChanged: _locked
                  ? null
                  : (value) => _update(() {
                        _nsfwManual = !value;
                        _nsfwPolicyDirty = true;
                      }),
            ),
          ],
        ),
      );

  Widget _bgHeroPreview() {
    if (_pendingBgFilePath != null) {
      return AspectRatio(
        aspectRatio: 16 / 9,
        child: Image.file(
          File(_pendingBgFilePath!),
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(
            color: placeholderBg(context),
            child: Center(
              child: Icon(
                Icons.broken_image,
                size: 48,
                color: placeholderIcon(context),
              ),
            ),
          ),
        ),
      );
    }
    if (_bgUrl.text.isEmpty) {
      return AspectRatio(
        aspectRatio: 16 / 9,
        child: Container(
          color: placeholderBg(context),
          child: Center(
            child: Icon(Icons.image, size: 48, color: placeholderIcon(context)),
          ),
        ),
      );
    }
    final url = _bgUrl.text.startsWith("http")
        ? _bgUrl.text
        : "$_baseUrl/api/files/backgrounds/${_bgUrl.text.split("/").last}?v=$_bgVersion";
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: Image.network(
        url,
        headers: mediaHeadersFor(url),
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => Container(
          color: placeholderBg(context),
          child: Center(
            child: Icon(
              Icons.broken_image,
              size: 48,
              color: placeholderIcon(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _coverPlaceholder() => Container(
        decoration: BoxDecoration(
          color: placeholderBg(context),
          borderRadius: BorderRadius.circular(12),
        ),
        width: 200,
        height: 280,
        child: Center(
          child: Icon(Icons.image, size: 64, color: placeholderIcon(context)),
        ),
      );

  String _versionSourceLabel(GameVersion version) {
    final type = version.sourceType.trim().toLowerCase();
    return switch (type) {
      "openlist" => "OpenList",
      "local" => "本地",
      "steam_patch" => "Steam 补丁库",
      "" => "本地",
      _ => version.sourceType,
    };
  }

  String _versionSourceDetail(GameVersion version) {
    final label = _versionSourceLabel(version);
    final path = version.sourcePath?.trim();
    if (path != null && path.isNotEmpty) return "$label · $path";
    return label;
  }

  Widget _sourceBadge(String label, String? id) {
    final active = id != null && id.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color:
              active ? Colors.green.withValues(alpha: 0.15) : cardBg(context),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color:
                active ? Colors.green.withValues(alpha: 0.35) : Colors.white24,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (active)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(
                  Icons.check_circle,
                  size: 12,
                  color: Colors.green[300],
                ),
              ),
            Text(
              label,
              style: AppText.label.copyWith(
                fontWeight: FontWeight.w500,
                color: active ? Colors.green[300] : Colors.grey,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Single unified download: search all sources → show results → compare → apply ──

  // ── Single unified download: search all sources → show results → compare → apply ──

  InputDecoration _dec({
    InputBorder? border,
    bool isDense = true,
    EdgeInsetsGeometry? contentPadding,
    String? hintText,
    String? labelText,
  }) {
    return InputDecoration(
      filled: true,
      fillColor: cardBg(context),
      border: border,
      isDense: isDense,
      contentPadding: contentPadding,
      hintText: hintText,
      labelText: labelText,
    );
  }
}
