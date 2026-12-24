part of '../steam_patch_screen.dart';

extension _ClientLibrary on _SteamPatchScreenState {
  Widget _buildClientTab() {
    return SteamPatchLayout(controls: _buildClientControlPanel(), results: _buildClientResultPanel);
  }

  Widget _buildClientControlPanel() {
    final hasDir = _commonDir != null && _commonDir!.isNotEmpty;
    return AppSurface(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.computer,
                  color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: AppGap.sm),
              const Text("本地库", style: AppText.title),
            ],
          ),
          const SizedBox(height: AppGap.lg),
          _buildDirRow(),
          const SizedBox(height: AppGap.lg),
          Wrap(
            spacing: AppGap.sm,
            runSpacing: AppGap.sm,
            children: [
              AppActionButton(
                icon: Icons.folder_open,
                label: hasDir ? "更换目录" : "选择目录",
                onPressed: _pickDirectory,
                filled: true,
              ),
              AppActionButton(
                icon: Icons.refresh,
                label: "刷新扫描",
                onPressed: hasDir && !_loading ? _scanAndCheck : null,
                busy: _loading,
              ),
            ],
          ),
          const SizedBox(height: AppGap.lg),
          if (_status != null) _buildStatusBar(),
          const SizedBox(height: AppGap.lg),
          Wrap(
            spacing: AppGap.sm,
            runSpacing: AppGap.sm,
            children: [
              AppMetricCard(
                label: "已匹配补丁",
                value: "${_availablePatches.length}",
                icon: Icons.sports_esports,
                color: Theme.of(context).colorScheme.primary,
              ),
              AppMetricCard(
                label: "可直接注入",
                value: "${_readyPatches.length}",
                icon: Icons.download_done,
                color: Colors.green,
              ),
            ],
          ),
          const SizedBox(height: AppGap.lg),
          Text(
            "提示：页面打开会自动读取上次 Steam 库并匹配补丁。需要重新同步时手动点击“刷新扫描”。",
            style: AppText.caption
                .copyWith(color: hintColor(context), height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _resultsHeading(String title, Widget search, Widget? badge) {
    return LayoutBuilder(builder: (_, constraints) {
      final text = Text(title, style: AppText.title);
      if (constraints.maxWidth < 480) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Wrap(spacing: AppGap.sm, runSpacing: AppGap.sm, children: [text, ?badge]),
          const SizedBox(height: AppGap.sm), search,
        ]);
      }
      return Row(children: [text, const SizedBox(width: AppGap.sm),
        Expanded(child: Align(alignment: Alignment.centerRight, child: SizedBox(width: 220, child: search))),
        if (badge != null) ...[const SizedBox(width: AppGap.sm), badge],
      ]);
    });
  }

  Widget _buildClientResultPanel(bool stacked) {
    Widget area({required Widget child}) => stacked ? child : Expanded(child: child);
    final query = _clientQuery.trim().toLowerCase();
    final available = query.isEmpty
        ? _availablePatches
        : _availablePatches.where((m) => _clientMatchHit(m, query)).toList();
    final noPatch = query.isEmpty
        ? _noPatchGames
        : _noPatchGames.where((m) => _clientMatchHit(m, query)).toList();
    return AppSurface(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
            child: _resultsHeading('补丁匹配结果', _buildSearchField(
                        controller: _clientSearchCtrl,
                        hint: "搜索游戏 / 补丁",
                        onChanged: (value) =>
                            _update(() => _clientQuery = value),
                      ), _matches.isNotEmpty ? AppStatusPill(
                    icon: Icons.check_circle_outline,
                    label: "${_readyPatches.length}/${_availablePatches.length} 可直接注入",
                    color: _readyPatches.isNotEmpty
                        ? Colors.green
                        : Colors.grey,
                  ) : null),
          ),
          Divider(height: 1, color: cardBorder(context)),
          if (_loading && _matches.isEmpty)
            area(child: const PagePending(label: '正在匹配补丁'))
          else if (_matches.isEmpty)
            area(child: _emptyClientState())
          else if (available.isEmpty && noPatch.isEmpty)
            area(
              child: Center(
                child: Text("没有匹配的补丁",
                    style:
                        AppText.bodyMedium.copyWith(color: hintColor(context))),
              ),
            )
          else
            area(
              child: AbsorbPointer(
                absorbing: _loading,
                child: ListView(
                primary: false,
                shrinkWrap: stacked,
                physics: stacked ? const NeverScrollableScrollPhysics() : null,
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
                children: [
                  if (available.isNotEmpty) ...[
                    _sectionHeader("已匹配补丁 (${available.length})",
                        Icons.download, Colors.green),
                    ...available.map((m) => _gameCard(m)),
                  ],
                  if (noPatch.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => _update(() => _showNoPatch = !_showNoPatch),
                      child: _sectionHeader(
                        "暂无补丁 (${noPatch.length})",
                        _showNoPatch ? Icons.expand_less : Icons.expand_more,
                        Colors.grey,
                      ),
                    ),
                    if (_showNoPatch)
                      ...noPatch.map((m) => _simpleCard(m)),
                  ],
                ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildDirRow() {
    final hasDir = _commonDir != null;
    final label = hasDir ? _commonDir! : "未选择 Steam 库目录";
    final textStyle = AppText.bodySmall.copyWith(
      color: hasDir ? null : Colors.grey[500],
      fontWeight: hasDir ? FontWeight.w500 : null,
    );
    return AppSurface(
      padding: const EdgeInsets.all(12),
      child: Row(children: [
        Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
                color: hasDir
                    ? Colors.blue.withValues(alpha: 0.12)
                    : cardBg(context),
                borderRadius: BorderRadius.circular(10)),
            child: Icon(Icons.folder,
                size: 22, color: hasDir ? Colors.blue[300] : Colors.grey[500])),
        const SizedBox(width: 12),
        Expanded(
          child: SteamLibraryPath(
            path: label,
            enabled: hasDir,
            style: textStyle,
          ),
        ),
      ]),
    );
  }

  Widget _buildStatusBar() {
    final available = _availablePatches.length;
    final color = available > 0 ? Colors.green : Colors.grey;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: color.withValues(alpha: 0.2))),
      child: Row(children: [
        Icon(available > 0 ? Icons.check_circle_outline : Icons.info_outline,
            size: 18, color: color[600]),
        const SizedBox(width: 8),
        Expanded(
            child: Text(_status!,
                style: AppText.bodySmall
                    .copyWith(color: color[700], fontWeight: FontWeight.w500))),
      ]),
    );
  }

  Widget _sectionHeader(String title, IconData icon, MaterialColor color) {
    return Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 4),
        child: Row(children: [
          Icon(icon, size: 16, color: color[600]),
          const SizedBox(width: 8),
          Text(title,
              style: AppText.bodySmall
                  .copyWith(color: color[700], fontWeight: FontWeight.w600)),
        ]));
  }

  Widget _gameCard(PatchMatch m) {
    final configuring = _configuring[m.appId];
    final state = configuring ?? _injectState[m.appId];
    final stage = state?.stage;
    final canInject = m.manifestReady;
    return AppSurface(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      radius: AppRadius.md,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        LayoutBuilder(builder: (_, box) {
          final identity = Row(children: [Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                  color: Colors.green.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8)),
              child: Icon(Icons.download, size: 18, color: Colors.green[600])),
          const SizedBox(width: 12),
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Text(m.gameName,
                    style: AppText.body.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text("AppID ${m.appId}  ·  ${m.installDir}",
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.bodySmall
                        .copyWith(color: subTextColor(context), fontSize: 11)),
              ])),
          ]);
          final actions = <Widget>[
          if (state == null)
            Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  OutlinedButton.icon(
                      onPressed: () => _jumpToServerPatch(m),
                      icon: const Icon(Icons.rule_folder_outlined, size: 16),
                      label: Text("跳转配置",
                          style: AppText.bodySmall
                              .copyWith(fontWeight: FontWeight.w600)),
                      style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          minimumSize: Size.zero)),
                  OutlinedButton.icon(
                      onPressed: () => _openGameDir(m),
                      icon: const Icon(Icons.folder_open, size: 16),
                      label: Text("打开目录",
                          style: AppText.bodySmall
                              .copyWith(fontWeight: FontWeight.w600)),
                      style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          minimumSize: Size.zero)),
                  if (canInject)
                    FilledButton.tonalIcon(
                        onPressed: () => _startInjection(m),
                        icon: const Icon(Icons.auto_fix_high, size: 16),
                        label: Text("注入",
                            style: AppText.bodySmall
                                .copyWith(fontWeight: FontWeight.w600)),
                        style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                            minimumSize: Size.zero))
                  else
                    Tooltip(
                       message: _isAdmin ? "选择智能配置或手动配置" : "请联系管理员配置此补丁",
                      child: FilledButton.tonalIcon(
                           onPressed: _isAdmin ? () => _configurePatch(m) : null,
                          icon: const Icon(Icons.auto_fix_high, size: 16),
                           label: Text(_isAdmin ? "规则待配置" : "待管理员配置",
                              style: AppText.bodySmall
                                  .copyWith(fontWeight: FontWeight.w600)),
                          style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 8),
                              minimumSize: Size.zero)),
                    ),
                ])
          else if (stage == PatchStage.paused)
            Row(mainAxisSize: MainAxisSize.min, children: [
              Text("已暂停",
                  style: AppText.bodySmall.copyWith(
                      color: Colors.orange[300], fontWeight: FontWeight.w600)),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => _startInjection(m),
                style: FilledButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                child: const Text("继续", style: TextStyle(fontSize: 12)),
              ),
              const SizedBox(width: 4),
              TextButton(
                onPressed: () => _cancelInjection(m.appId),
                style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                child: Text("取消",
                    style: AppText.label.copyWith(color: Colors.red)),
              ),
            ])
          else if (stage != PatchStage.failed)
              Row(mainAxisSize: MainAxisSize.min, children: [
                if (configuring == null && (stage == PatchStage.downloading || stage == PatchStage.retrying))
                  TextButton(
                    onPressed: () => _pauseInjection(m.appId),
                    style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    child: const Text("暂停", style: TextStyle(fontSize: 12)),
                  ),
                if (configuring == null && stage != PatchStage.requestingLink && stage != PatchStage.cancelling)
                  TextButton(
                    onPressed: () => _cancelInjection(m.appId),
                    style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    child: Text("取消", style: AppText.label.copyWith(color: Colors.red)),
                  ),
                const SizedBox(width: 4),
                const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2)),
              ])
          else
            Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(child: Text(state.error ?? '注入失败',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodySmall.copyWith(color: Colors.red[200]))),
              IconButton(
                  icon: const Icon(Icons.close, size: 14),
                  onPressed: () => _update(() => _injectState.remove(m.appId)),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints()),
            ]),
          ];
          return box.maxWidth < 550 || stage == PatchStage.failed
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [identity, const SizedBox(height: 6), ...actions])
              : Row(children: [Expanded(child: identity), ...actions]);
        }),
        if (m.patchFilename != null && state == null)
          Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(children: [
                _typeBadge(m.type),
                const SizedBox(width: 6),
                _manifestBadge(
                  m.manifestStatus,
                  manualRules: m.analysisMode == "manual",
                ),
                const Spacer(),
                Text(formatPatchSize(m.patchSize),
                    style: AppText.bodySmall.copyWith(
                        color: Colors.green[700], fontWeight: FontWeight.w600)),
              ])),
        if (state != null && stage != PatchStage.failed && stage != PatchStage.paused) ...[
          const SizedBox(height: 6),
          PatchProgressBar(state, key: ValueKey(m.appId)),
        ],
      ]),
    );
  }

  Widget _simpleCard(PatchMatch m) {
    return AppSurface(
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      radius: AppRadius.sm,
      child: Row(children: [
        Icon(Icons.block, size: 14, color: subTextColor(context)),
        const SizedBox(width: 10),
        Expanded(
            child: Text(m.gameName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    AppText.bodySmall.copyWith(color: subTextColor(context)))),
        IconButton(
          icon: const Icon(Icons.folder_open, size: 16),
          tooltip: "打开目录",
          onPressed: () => _openGameDir(m),
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.all(6),
          constraints: const BoxConstraints(),
        ),
        const SizedBox(width: 6),
        Text("AppID ${m.appId}",
            style: AppText.bodySmall
                .copyWith(color: subTextColor(context), fontSize: 11)),
      ]),
    );
  }

  Widget _emptyClientState() {
    final hasDir = _commonDir != null && _commonDir!.isNotEmpty;
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.inventory_2_outlined,
            size: 48, color: placeholderIcon(context)),
        const SizedBox(height: 12),
        Text(hasDir ? "未发现 Steam 游戏或补丁匹配结果" : "选择 Steam 库目录开始扫描",
            style: AppText.bodyMedium.copyWith(color: hintColor(context))),
      ]),
    );
  }

  // ── Server tab ──
}
