part of '../game_detail_screen.dart';

extension _Mobile on _GameDetailScreenState {
  Widget _body(GameDetail? game, String name) {
    if (game == null && !_isLoading) {
      return AppStateView(
        icon: Icons.search_off_outlined,
        title: '无法读取游戏详情',
        message: '该条目可能已被删除或服务器暂时无法返回详情',
        action: FilledButton(onPressed: () => _load(), child: const Text('重试')),
      );
    }
    final summary = widget.summary;
    if (game == null && summary == null) {
      return const PagePending(label: '正在读取游戏详情');
    }
    final company = game == null
        ? summary?.companyName ?? summary?.developer
        : game.companyName ?? game.developer;
    final hasCover = (game == null ? summary?.coverPath : game.coverPath)?.isNotEmpty == true;
    final cs = Theme.of(context).colorScheme;
    return AbsorbPointer(
      absorbing: _isLoading && game != null,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 32),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1420),
            child: LayoutBuilder(
              builder: (ctx, constraints) {
                final w = constraints.maxWidth;
                final useDesktopLayout = !Platform.isAndroid ||
                    MediaQuery.sizeOf(context).shortestSide > 600;
                if (useDesktopLayout && w >= 720) {
                  return _buildDesktopDetail(game);
                }
                final wide = w > 500;
                final coverW = wide ? (w > 700 ? 200.0 : 150.0) : 130.0;
                final coverH = coverW * 1.4;
                return Column(
                  children: [
                    _mobileHero(game, wide),
                    // ── Header ──
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        wide ? 32 : 8,
                        wide ? 20 : 10,
                        wide ? 32 : 8,
                        0,
                      ),
                      child: wide
                          ? Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        name,
                                        style: const TextStyle(
                                          fontSize: 28,
                                          fontWeight: FontWeight.bold,
                                          height: 1.2,
                                        ),
                                      ),
                                      if (company != null) ...[
                                        const SizedBox(height: 6),
                                        Row(
                                          children: [
                                            Icon(
                                              Icons.business,
                                              size: 16,
                                              color: subTextColor(context),
                                            ),
                                            const SizedBox(width: 6),
                                            Expanded(child: Text(
                                              company,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 16,
                                                color: subTextColor(context),
                                              ),
                                            )),
                                          ],
                                        ),
                                      ],
                                      const SizedBox(height: 16),
                                      if (game != null && game.versions.isNotEmpty)
                                        FilledButton.icon(
                                          onPressed: () =>
                                              _showDownloadDialog(game),
                                          icon: const Icon(
                                            Icons.download,
                                            size: 18,
                                          ),
                                          label: const Text("下载游戏"),
                                          style: FilledButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 20,
                                              vertical: 12,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 24),
                                Container(
                                  width: coverW,
                                  height: coverH,
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(14),
                                    boxShadow: [
                                      BoxShadow(
                                        color: cs.primary.withValues(
                                          alpha: 0.3,
                                        ),
                                        blurRadius: 24,
                                        offset: const Offset(0, 12),
                                      ),
                                      BoxShadow(
                                        color: Colors.black.withValues(
                                          alpha: 0.2,
                                        ),
                                        blurRadius: 8,
                                        offset: const Offset(0, 4),
                                      ),
                                    ],
                                    border: Border.all(
                                      color: cs.outlineVariant.withValues(
                                        alpha: 0.5,
                                      ),
                                    ),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(14),
                                    child: _cover(game),
                                  ),
                                ),
                              ],
                            )
                          // Narrow: cover top, name centered below
                          : Column(
                              children: [
                                if (hasCover)
                                  Center(
                                    child: Container(
                                      width: coverW,
                                      height: coverH,
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(14),
                                        boxShadow: [
                                          BoxShadow(
                                            color: cs.primary.withValues(
                                              alpha: 0.2,
                                            ),
                                            blurRadius: 20,
                                            offset: const Offset(0, 8),
                                          ),
                                        ],
                                        border: Border.all(
                                          color: cs.outlineVariant.withValues(
                                            alpha: 0.4,
                                          ),
                                        ),
                                      ),
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(14),
                                        child: _cover(game),
                                      ),
                                    ),
                                  ),
                                const SizedBox(height: 10),
                                Text(
                                  name,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.bold,
                                    height: 1.2,
                                  ),
                                ),
                                if (company != null) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    company,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 14,
                                      color: subTextColor(context),
                                    ),
                                  ),
                                ],
                                if (game != null && game.versions.isNotEmpty) ...[
                                  const SizedBox(height: 12),
                                  Center(
                                    child: FilledButton.icon(
                                      onPressed: () =>
                                          _showDownloadDialog(game),
                                      icon: const Icon(
                                        Icons.download,
                                        size: 18,
                                      ),
                                      label: const Text("下载游戏"),
                                      style: FilledButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 20,
                                          vertical: 10,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                    ),

                    // ── Body: responsive ──
                    if (game == null)
                      const PagePending(label: '正在读取游戏详情')
                    else
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        wide ? 32 : 8,
                        24,
                        wide ? 32 : 8,
                        0,
                      ),
                      child: wide
                          ? Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // Left: description + tags
                                Expanded(
                                  flex: 5,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      _section(
                                        "简介",
                                        Icons.description_outlined,
                                      ),
                                      Container(
                                        padding: const EdgeInsets.all(18),
                                        decoration: BoxDecoration(
                                          color: cardBg(context),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: cardBorder(context),
                                          ),
                                        ),
                                        child: GameDescription(
                                          description: game.description,
                                          style: AppText.body.copyWith(
                                            height: 1.7,
                                            color:
                                                game.description?.isNotEmpty ==
                                                        true
                                                    ? null
                                                    : Colors.grey[500],
                                          ),
                                        ),
                                      ),
                                      if (game.tags.isNotEmpty) ...[
                                        const SizedBox(height: 20),
                                        _section("标签", Icons.sell_outlined),
                                        _tagCard(game.tags, compact: true),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 28),
                                // Right: info + versions
                                Expanded(
                                  flex: 4,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      _section("详细信息", Icons.info_outline),
                                      _fieldCard(
                                        children: [
                                          _infoRow(
                                            "开发商",
                                            game.developer,
                                            Icons.business,
                                          ),
                                          _divider(),
                                          _infoRow(
                                            "别名",
                                            game.alias,
                                            Icons.alt_route,
                                          ),
                                          _divider(),
                                          _infoRow(
                                            "发售日",
                                            game.releaseDate,
                                            Icons.calendar_today,
                                          ),
                                          _divider(),
                                          _infoRow(
                                            "平均游戏时长",
                                            _formatPlaytime(game),
                                            Icons.timer,
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 20),
                                      _section("元数据", Icons.storage_outlined),
                                      _mobileMetadataCard(game),
                                      const SizedBox(height: 20),
                                      _section("版本", Icons.folder_outlined),
                                      if (game.versions.isEmpty)
                                        _hintCard("暂无版本信息")
                                      else
                                        _fieldCard(
                                          children: game.versions
                                              .asMap()
                                              .entries
                                              .map((
                                            e,
                                          ) {
                                            final v = e.value;
                                            final isLast = e.key ==
                                                game.versions.length - 1;
                                            return Column(
                                              children: [
                                                Padding(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                    vertical: 10,
                                                  ),
                                                  child: Row(
                                                    children: [
                                                      Icon(
                                                        Icons
                                                            .insert_drive_file_outlined,
                                                        size: 18,
                                                        color: hintColor(
                                                          context,
                                                        ),
                                                      ),
                                                      const SizedBox(width: 10),
                                                      Expanded(
                                                        child: Column(
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment
                                                                  .start,
                                                          children: [
                                                            Text(
                                                              v.filename,
                                                              maxLines: 1,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                              style:
                                                                  const TextStyle(
                                                                fontSize: 14,
                                                              ),
                                                            ),
                                                            const SizedBox(
                                                              height: 2,
                                                            ),
                                                            Text(
                                                              _versionSourceDetail(
                                                                v,
                                                              ),
                                                              maxLines: 1,
                                                              overflow:
                                                                  TextOverflow
                                                                      .ellipsis,
                                                              style: AppText
                                                                  .caption
                                                                  .copyWith(
                                                                color:
                                                                    hintColor(
                                                                  context,
                                                                ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                      const SizedBox(width: 12),
                                                      Container(
                                                        padding:
                                                            const EdgeInsets
                                                                .symmetric(
                                                          horizontal: 10,
                                                          vertical: 4,
                                                        ),
                                                        decoration:
                                                            BoxDecoration(
                                                          borderRadius:
                                                              BorderRadius
                                                                  .circular(
                                                            12,
                                                          ),
                                                          color: _platformColor(
                                                            v.platform,
                                                          ).withValues(
                                                            alpha: 0.15,
                                                          ),
                                                        ),
                                                        child: Text(
                                                          v.platform,
                                                          style: AppText.label
                                                              .copyWith(
                                                            fontWeight:
                                                                FontWeight.w500,
                                                            color:
                                                                _platformColor(
                                                              v.platform,
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 10),
                                                      Text(
                                                        _formatSize(v.fileSize),
                                                        style: AppText.label
                                                            .copyWith(
                                                          color: hintColor(
                                                            context,
                                                          ),
                                                        ),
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
                                  ),
                                ),
                              ],
                            )
                          // Narrow: single column
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _section("简介", Icons.description_outlined),
                                Container(
                                  padding: const EdgeInsets.all(18),
                                  decoration: BoxDecoration(
                                    color: cardBg(context),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: cardBorder(context),
                                    ),
                                  ),
                                  child: GameDescription(
                                    description: game.description,
                                    style: AppText.body.copyWith(
                                      height: 1.7,
                                      color: game.description?.isNotEmpty == true
                                          ? null
                                          : Colors.grey[500],
                                    ),
                                  ),
                                ),
                                if (game.tags.isNotEmpty) ...[
                                  const SizedBox(height: 20),
                                  _section("标签", Icons.sell_outlined),
                                  _tagCard(game.tags, compact: true),
                                ],
                                const SizedBox(height: 20),
                                _section("详细信息", Icons.info_outline),
                                _fieldCard(
                                  children: [
                                    _infoRow(
                                      "开发商",
                                      game.developer,
                                      Icons.business,
                                    ),
                                    _divider(),
                                    _infoRow(
                                      "别名",
                                      game.alias,
                                      Icons.alt_route,
                                    ),
                                    _divider(),
                                    _infoRow(
                                      "发售日",
                                      game.releaseDate,
                                      Icons.calendar_today,
                                    ),
                                    _divider(),
                                    _infoRow(
                                      "平均游戏时长",
                                      _formatPlaytime(game),
                                      Icons.timer,
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 20),
                                _section("元数据", Icons.storage_outlined),
                                _mobileMetadataCard(game),
                                const SizedBox(height: 20),
                                _section("版本", Icons.folder_outlined),
                                if (game.versions.isEmpty)
                                  _hintCard("暂无版本信息")
                                else
                                  _fieldCard(
                                    children:
                                        game.versions.asMap().entries.map((
                                      e,
                                    ) {
                                      final v = e.value;
                                      final isLast =
                                          e.key == game.versions.length - 1;
                                      return Column(
                                        children: [
                                          Padding(
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 10,
                                            ),
                                            child: Row(
                                              children: [
                                                Icon(
                                                  Icons
                                                      .insert_drive_file_outlined,
                                                  size: 18,
                                                  color: hintColor(context),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .start,
                                                    children: [
                                                      Text(
                                                        v.filename,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: const TextStyle(
                                                          fontSize: 14,
                                                        ),
                                                      ),
                                                      const SizedBox(height: 2),
                                                      Text(
                                                        _versionSourceDetail(v),
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: AppText.caption
                                                            .copyWith(
                                                          color: hintColor(
                                                              context),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                const SizedBox(width: 12),
                                                Container(
                                                  padding: const EdgeInsets
                                                      .symmetric(
                                                    horizontal: 10,
                                                    vertical: 4,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                      12,
                                                    ),
                                                    color: _platformColor(
                                                      v.platform,
                                                    ).withValues(alpha: 0.15),
                                                  ),
                                                  child: Text(
                                                    v.platform,
                                                    style:
                                                        AppText.label.copyWith(
                                                      fontWeight:
                                                          FontWeight.w500,
                                                      color: _platformColor(
                                                        v.platform,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 10),
                                                Text(
                                                  _formatSize(v.fileSize),
                                                  style: AppText.label.copyWith(
                                                    color: hintColor(context),
                                                  ),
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
                            ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
