part of '../game_edit_screen.dart';

extension _Mobile on _GameEditScreenState {
  Widget _mobileEditor(GameDetail g, {required bool hasCover}) {
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _mobileHeader(g, hasCover: hasCover),
                if (_locked) ...[
                  const SizedBox(height: 12),
                  _lockedBanner(),
                ],
                const SizedBox(height: 12),
                _mobileTabs(),
                const SizedBox(height: 12),
                _mobileBody(hasCover: hasCover),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
        _mobileBottomBar(),
      ],
    );
  }

  Widget _mobileHeader(GameDetail g, {required bool hasCover}) {
    final developer = _dev.text.trim().isNotEmpty
        ? _dev.text.trim()
        : (g.companyName ?? "").trim();
    final subtitle = developer.isEmpty ? "无公司信息" : developer;
    final completeness = _editCompleteness();
    final completenessColor = completeness >= 80
        ? Colors.green
        : completeness >= 55
            ? Colors.orange
            : Colors.red;

    return _mobilePanel(
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _coverPreview(hasCover: hasCover, width: 78),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _name,
                  maxLines: 2,
                  minLines: 1,
                  enabled: !_locked,
                  style: AppText.title.copyWith(
                    fontWeight: FontWeight.w800,
                    height: 1.18,
                  ),
                  decoration: _dec(
                    border: InputBorder.none,
                    isDense: true,
                    hintText: "游戏名称",
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodySmall.copyWith(
                    color: subTextColor(context),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _mobileStatusChip(
                      icon: Icons.fact_check_outlined,
                      label: "完整度 $completeness%",
                      color: completenessColor,
                    ),
                    if (_isNsfw)
                      _mobileStatusChip(
                        icon: Icons.visibility_off_outlined,
                        label: "NSFW",
                        color: Colors.pink,
                      ),
                    _sourceBadge("VNDB", _vndb.text.trim()),
                    _sourceBadge("Steam", _steam.text.trim()),
                    _sourceBadge("Bangumi", _bgm.text.trim()),
                    _sourceBadge("Hikarinagi", _hikarinagi.text.trim()),
                    _sourceBadge("NextMoe", _nextmoe.text.trim()),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _mobileTabs() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: AppSegmentedTabs(
        selectedIndex: _mobileSection,
        onChanged: (index) => _update(() => _mobileSection = index),
        tabs: const [
          AppSegmentedTab(0, Icons.edit_note_outlined, "基础"),
          AppSegmentedTab(1, Icons.perm_media_outlined, "媒体"),
          AppSegmentedTab(2, Icons.folder_outlined, "版本"),
          AppSegmentedTab(3, Icons.notes_outlined, "备注"),
        ],
      ),
    );
  }

  Widget _mobileBody({required bool hasCover}) {
    return AnimatedSwitcher(
      duration: AppMotion.normal,
      switchInCurve: AppMotion.curve,
      switchOutCurve: AppMotion.curve,
      child: KeyedSubtree(
        key: ValueKey(_mobileSection),
        child: switch (_mobileSection) {
          1 => _mobileMedia(hasCover: hasCover),
          2 => _mobileVersions(),
          3 => _mobileNotes(),
          _ => _mobileBasics(),
        },
      ),
    );
  }

  Widget _mobileBasics() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _mobilePanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSectionTitle(
                icon: Icons.info_outline,
                title: "基础信息",
                subtitle: "优先编辑检索和展示都会使用的字段",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "开发商",
                _dev,
                icon: Icons.business_outlined,
                hintText: "开发商 / 社团",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "别名",
                _alias,
                icon: Icons.alt_route_outlined,
                hintText: "用于搜索与排序，可留空",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "发售日",
                _date,
                icon: Icons.calendar_today_outlined,
                hintText: "YYYY-MM-DD",
              ),
              const SizedBox(height: 14),
              _mobileReadonlyField(
                "平均时长",
                _formatLengthValue(),
                icon: Icons.schedule_outlined,
                muted: _lengthMinutes <= 0 && _lengthCategory <= 0,
                onDelete: (!_locked && (_lengthMinutes > 0 || _lengthCategory > 0))
                    ? _clearLengthMetadata
                    : null,
                deleteTooltip: "清除平均时长",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "VNDB ID",
                _vndb,
                icon: Icons.tag_outlined,
                hintText: "v12345",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "Steam ID",
                _steam,
                icon: Icons.tag_outlined,
                hintText: "Steam App ID",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "Bangumi ID",
                _bgm,
                icon: Icons.tag_outlined,
                hintText: "Bangumi subject ID",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "Hikarinagi ID",
                _hikarinagi,
                icon: Icons.tag_outlined,
                hintText: "Hikarinagi game ID",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "NextMoe ID",
                _nextmoe,
                icon: Icons.tag_outlined,
                hintText: "NextMoe 作品 ID",
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _mobileTagPanel(),
        const SizedBox(height: 12),
        _editCompletenessCard(),
      ],
    );
  }

  Widget _mobileMedia({required bool hasCover}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _mobilePanel(
          padding: EdgeInsets.zero,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Stack(
                  children: [
                    NsfwImage(
                      isNsfw: _isNsfw,
                      child: _bgHeroPreview(),
                    ),
                    Positioned(
                      left: 12,
                      bottom: 12,
                      child: _mobileMediaLabel(
                        icon: Icons.landscape_outlined,
                        label: "背景",
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: _locked ? null : () => _pickLocalImage(cover: false),
                        icon: const Icon(Icons.add_photo_alternate_outlined),
                        label: const Text("上传背景"),
                      ),
                      OutlinedButton.icon(
                        onPressed: _locked ? null : () => _promptImageUrl(cover: false),
                        icon: const Icon(Icons.link_outlined),
                        label: const Text("背景 URL"),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _mobilePanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSectionTitle(
                icon: Icons.image_outlined,
                title: "封面",
                subtitle: "用于列表、详情页和下载任务展示",
              ),
              const SizedBox(height: 14),
              Center(child: _coverPreview(hasCover: hasCover, width: 144)),
              const SizedBox(height: 14),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _locked ? null : () => _pickLocalImage(cover: true),
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                    label: const Text("上传封面"),
                  ),
                  OutlinedButton.icon(
                    onPressed: _locked ? null : () => _promptImageUrl(cover: true),
                    icon: const Icon(Icons.link_outlined),
                    label: const Text("封面 URL"),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _mobilePanel(
          child: _nsfwControls(),
        ),
      ],
    );
  }

  Widget _mobileVersions() {
    return _mobilePanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppSectionTitle(
            icon: Icons.folder_outlined,
            title: "版本",
            subtitle: _versions.isEmpty
                ? "暂无可管理版本"
                : "${_versions.length} 个版本",
            trailing: OutlinedButton.icon(
              onPressed: _locked ? null : _mergeGameDialog,
              icon: const Icon(Icons.merge_outlined, size: 16),
              label: const Text("合并"),
            ),
          ),
          const SizedBox(height: 14),
          if (_versions.isEmpty)
            _hintCard("暂无版本信息")
          else
            Column(
              children: _versions.asMap().entries.map((entry) {
                final version = entry.value;
                final isLast = entry.key == _versions.length - 1;
                return Padding(
                  padding: EdgeInsets.only(bottom: isLast ? 0 : 10),
                  child: _mobileVersionCard(version),
                );
              }).toList(),
            ),
        ],
      ),
    );
  }

  Widget _mobileNotes() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _mobilePanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSectionTitle(
                icon: Icons.description_outlined,
                title: "简介",
                subtitle: "详情页展示的主要正文",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "简介内容",
                _desc,
                icon: Icons.article_outlined,
                maxLines: 9,
                hintText: "游戏简介...",
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _mobilePanel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const AppSectionTitle(
                icon: Icons.note_outlined,
                title: "备注",
                subtitle: "仅用于本地管理记录",
              ),
              const SizedBox(height: 14),
              _mobileTextField(
                "个人备注",
                _notes,
                icon: Icons.sticky_note_2_outlined,
                maxLines: 5,
                hintText: "个人备注...",
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _mobilePanel({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(16),
  }) {
    return AppSurface(
      padding: padding,
      radius: AppRadius.lg,
      child: child,
    );
  }

  Widget _mobileReadonlyField(
    String label,
    String value, {
    IconData? icon,
    VoidCallback? onDelete,
    String? deleteTooltip,
    bool muted = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 16, color: sectionIconColor(context)),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: AppText.label.copyWith(
                color: subTextColor(context),
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: Text(
                value,
                style: AppText.body.copyWith(
                  height: 1.45,
                  color: muted ? hintColor(context) : null,
                ),
              ),
            ),
            if (onDelete != null)
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 20),
                color: hintColor(context),
                tooltip: deleteTooltip ?? "清除",
                onPressed: onDelete,
                visualDensity: VisualDensity.compact,
              ),
          ],
        ),
      ],
    );
  }

  Widget _mobileTextField(
    String label,
    TextEditingController controller, {
    IconData? icon,
    int maxLines = 1,
    String? hintText,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 16, color: sectionIconColor(context)),
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: AppText.label.copyWith(
                color: subTextColor(context),
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 7),
        TextField(
          controller: controller,
          maxLines: maxLines,
          enabled: !_locked,
          decoration: _dec(
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AppRadius.md),
            ),
            hintText: hintText,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 11,
            ),
          ),
          style: AppText.body.copyWith(height: 1.45),
        ),
      ],
    );
  }

  Widget _mobileVersionCard(GameVersion version) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cardBg(context).withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: cardBorder(context).withValues(alpha: 0.72)),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: _platformColor(version.platform).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: Icon(
              Icons.insert_drive_file_outlined,
              size: 20,
              color: _platformColor(version.platform),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  version.filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyMedium.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _versionSourceDetail(version),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.caption.copyWith(color: hintColor(context)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              color: _platformColor(version.platform).withValues(alpha: 0.15),
            ),
            child: Text(
              version.platform,
              style: AppText.caption.copyWith(
                fontWeight: FontWeight.w800,
                color: _platformColor(version.platform),
              ),
            ),
          ),
          PopupMenuButton<String>(
            enabled: !_locked,
            icon: const Icon(Icons.more_vert, size: 18),
            onSelected: (action) {
              if (action == "move") _moveVersionDialog(version);
              if (action == "platform") _changeVersionPlatform(version);
              if (action == "password") _changeVersionPassword(version);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: "platform",
                child: Text("修改平台"),
              ),
              PopupMenuItem(
                value: "password",
                child: Text("预填解压密码"),
              ),
              PopupMenuItem(
                value: "move",
                child: Text("移动到其他游戏..."),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _mobileMediaLabel({required IconData icon, required String label}) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.46),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Text(
              label,
              style: AppText.caption.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mobileStatusChip({
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.20)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 5),
          Text(
            label,
            style: AppText.caption.copyWith(
              color: color,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }

  Widget _mobileBottomBar() {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        decoration: BoxDecoration(
          color: cs.surface.withValues(alpha: 0.94),
          border: Border(
            top: BorderSide(color: cardBorder(context).withValues(alpha: 0.86)),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.10),
              blurRadius: 18,
              offset: const Offset(0, -8),
            ),
          ],
        ),
        child: Row(
          children: [
            TextButton.icon(
              onPressed: _locked ? null : _confirmDelete,
              icon: const Icon(Icons.delete_outline),
              label: const Text("删除"),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                onPressed: (_saving || _locked) ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: const Text("保存"),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
