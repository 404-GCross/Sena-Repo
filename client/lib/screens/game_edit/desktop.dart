part of '../game_edit_screen.dart';

extension _Desktop on _GameEditScreenState {
  Widget _desktopEditor(GameDetail g, {required bool hasCover}) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 320,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _desktopMediaPanel(hasCover: hasCover),
                    const SizedBox(height: 16),
                    _editCompletenessCard(),
                    const SizedBox(height: 16),
                    _desktopSourcePanel(g),
                  ],
                ),
              ),
              const SizedBox(width: 24),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_locked) ...[
                      _lockedBanner(),
                      const SizedBox(height: 16),
                    ],
                    _desktopTitlePanel(g),
                    const SizedBox(height: 16),
                    _desktopMetadataPanel(g),
                    const SizedBox(height: 16),
                    _desktopTagPanel(),
                    const SizedBox(height: 16),
                    _desktopTextPanel(
                      title: "简介",
                      icon: Icons.description_outlined,
                      controller: _desc,
                      hintText: "游戏简介...",
                      maxLines: 9,
                    ),
                    const SizedBox(height: 16),
                    _desktopVersionPanel(),
                    const SizedBox(height: 16),
                    _desktopTextPanel(
                      title: "备注",
                      icon: Icons.note_outlined,
                      controller: _notes,
                      hintText: "个人备注...",
                      maxLines: 5,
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

  Widget _desktopPanel({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(18),
  }) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: cardBorder(context)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _desktopMediaPanel({required bool hasCover}) {
    return _desktopPanel(
      padding: EdgeInsets.zero,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MouseRegion(
              onEnter: (_) => _update(() => _desktopBgActionsHovered = true),
              onExit: (_) => _update(() => _desktopBgActionsHovered = false),
              child: Stack(
                children: [
                  NsfwImage(
                    isNsfw: _isNsfw && !_desktopBgActionsHovered,
                    child: _bgHeroPreview(),
                  ),
                  Positioned.fill(
                    child: AnimatedOpacity(
                      opacity: _desktopBgActionsHovered ? 1 : 0,
                      duration: const Duration(milliseconds: 140),
                      curve: Curves.easeOut,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Colors.black.withValues(alpha: 0.28),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 12,
                    right: 12,
                    bottom: 12,
                    child: IgnorePointer(
                      ignoring: !_desktopBgActionsHovered,
                      child: AnimatedOpacity(
                        opacity: _desktopBgActionsHovered ? 1 : 0,
                        duration: const Duration(milliseconds: 140),
                        curve: Curves.easeOut,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: _locked ? null : () => _pickLocalImage(cover: false),
                              icon: const Icon(Icons.add_photo_alternate_outlined),
                              label: const Text("背景"),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: _locked ? null : () => _promptImageUrl(cover: false),
                              icon: const Icon(Icons.link),
                              label: const Text("URL"),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 20),
              child: Column(
                children: [
                  _coverPreview(hasCover: hasCover),
                  const SizedBox(height: 12),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _locked ? null : () => _pickLocalImage(cover: true),
                        icon: const Icon(Icons.add_photo_alternate_outlined),
                        label: const Text("上传封面"),
                      ),
                      OutlinedButton.icon(
                        onPressed: _locked ? null : () => _promptImageUrl(cover: true),
                        icon: const Icon(Icons.link),
                        label: const Text("封面 URL"),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _desktopSourcePanel(GameDetail g) {
    return _desktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _section("来源 ID", Icons.tag_outlined),
          const SizedBox(height: 2),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _sourceBadge("VNDB", g.vndbId),
              _sourceBadge("Steam", g.steamId),
              _sourceBadge("Bangumi", g.bangumiId),
              _sourceBadge("Hikarinagi", g.hikarinagiId),
            ],
          ),
          const SizedBox(height: 14),
          _nsfwControls(),
        ],
      ),
    );
  }

  Widget _desktopTitlePanel(GameDetail g) {
    final company = g.companyName?.trim();
    return _desktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _name,
            enabled: !_locked,
            style: AppText.headline.copyWith(
              fontWeight: FontWeight.w800,
              height: 1.15,
            ),
            decoration: _dec(
              border: InputBorder.none,
              isDense: true,
              hintText: "游戏名称",
            ),
          ),
          const SizedBox(height: 8),
          Text(
            company == null || company.isEmpty ? "无公司信息" : company,
            style: AppText.bodyMedium.copyWith(color: subTextColor(context)),
          ),
        ],
      ),
    );
  }

  Widget _desktopMetadataPanel(GameDetail g) {
    return _desktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _section("基础信息", Icons.info_outline),
          _field(
            "开发商",
            _dev,
            icon: Icons.business,
            sourceId: g.vndbId,
          ),
          _divider(),
          _field(
            "别名",
            _alias,
            icon: Icons.alt_route,
            sourceId: null,
          ),
          _divider(),
          _field(
            "发售日",
            _date,
            icon: Icons.calendar_today,
            sourceId: g.vndbId,
          ),
          _divider(),
          _readonlyField(
            "平均时长",
            _formatLengthValue(),
            icon: Icons.schedule,
            muted: _lengthMinutes <= 0 && _lengthCategory <= 0,
            onDelete: (!_locked && (_lengthMinutes > 0 || _lengthCategory > 0))
                ? _clearLengthMetadata
                : null,
            deleteTooltip: "清除平均时长",
          ),
          _divider(),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _field(
                  "VNDB ID",
                  _vndb,
                  icon: Icons.tag,
                  sourceId: g.vndbId?.isNotEmpty == true ? g.vndbId : null,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _field(
                  "Steam ID",
                  _steam,
                  icon: Icons.tag,
                  sourceId: g.steamId?.isNotEmpty == true ? g.steamId : null,
                ),
              ),
            ],
          ),
          _divider(),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _field(
                  "Bangumi ID",
                  _bgm,
                  icon: Icons.tag,
                  sourceId:
                      g.bangumiId?.isNotEmpty == true ? g.bangumiId : null,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _field(
                  "Hikarinagi ID",
                  _hikarinagi,
                  icon: Icons.tag,
                  sourceId: g.hikarinagiId?.isNotEmpty == true
                      ? g.hikarinagiId
                      : null,
                ),
              ),
            ],
          ),
          _divider(),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _field(
                  "NextMoe ID",
                  _nextmoe,
                  icon: Icons.tag,
                  sourceId:
                      g.nextmoeId?.isNotEmpty == true ? g.nextmoeId : null,
                ),
              ),
              const SizedBox(width: 12),
              const Expanded(child: SizedBox()),
            ],
          ),
        ],
      ),
    );
  }

  Widget _desktopTextPanel({
    required String title,
    required IconData icon,
    required TextEditingController controller,
    required String hintText,
    required int maxLines,
  }) {
    return _desktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _section(title, icon),
          TextField(
            controller: controller,
            maxLines: maxLines,
            enabled: !_locked,
            decoration: _dec(
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              hintText: hintText,
            ),
            style: AppText.body.copyWith(height: 1.6),
          ),
        ],
      ),
    );
  }

  Widget _desktopVersionPanel() {
    return _desktopPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _section("版本", Icons.folder_outlined),
          if (_versions.isEmpty)
            _hintCard("暂无版本信息")
          else ...[
            Column(
              children: _versions.asMap().entries.map((entry) {
                final version = entry.value;
                final isLast = entry.key == _versions.length - 1;
                return Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          Icon(
                            Icons.insert_drive_file_outlined,
                            size: 18,
                            color: hintColor(context),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  version.filename,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.bodyMedium,
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  _versionSourceDetail(version),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.caption.copyWith(
                                    color: hintColor(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(999),
                              color: _platformColor(version.platform)
                                  .withValues(alpha: 0.15),
                            ),
                            child: Text(
                              version.platform,
                              style: AppText.label.copyWith(
                                fontWeight: FontWeight.w700,
                                color: _platformColor(version.platform),
                              ),
                            ),
                          ),
                          PopupMenuButton<String>(
                            enabled: !_locked,
                            icon: const Icon(Icons.more_vert, size: 18),
                            onSelected: (action) {
                              if (action == "move") _moveVersionDialog(version);
                              if (action == "platform") {
                                _changeVersionPlatform(version);
                              }
                              if (action == "password") {
                                _changeVersionPassword(version);
                              }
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
                    ),
                    if (!isLast) _divider(),
                  ],
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }
}
