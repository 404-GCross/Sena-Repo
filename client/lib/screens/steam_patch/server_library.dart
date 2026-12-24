part of '../steam_patch_screen.dart';

extension _ServerLibrary on _SteamPatchScreenState {
  Widget _buildServerTab() {
    return SteamPatchLayout(controls: _buildServerControlPanel(), results: _buildServerResultPanel);
  }

  Widget _buildServerControlPanel() {
    final missingAppIds = _serverPatches.where((p) {
      final appId = (p["app_id"] ?? "").toString();
      return appId.isEmpty || appId == "None" || appId == "null";
    }).length;
    final pendingRules = _serverPatches
        .where((p) => (p["manifest_status"] ?? "pending") != "confirmed")
        .length;
    return AppSurface(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.dns_outlined,
                  color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: AppGap.sm),
              const Text("补丁配置", style: AppText.title),
            ],
          ),
          const SizedBox(height: AppGap.lg),
          if (_isAdmin) ...[
            Wrap(
              spacing: AppGap.sm,
              runSpacing: AppGap.sm,
              children: [
                AppActionButton(
                  icon: Icons.refresh,
                  label: "刷新",
                  onPressed: _serverLoading ? null : _loadServerPatches,
                  busy: _serverLoading,
                  filled: true,
                ),
                AppActionButton(
                  icon: Icons.folder,
                  label: "扫描补丁",
                  onPressed: _serverLoading ? null : _pickScanMode,
                ),
                AppActionButton(
                  icon: Icons.search,
                  label: "批量刮削 ID",
                  onPressed: _serverLoading || _rescraping ? null : _rescrapeAll,
                  busy: _rescraping,
                ),
              ],
            ),
            const SizedBox(height: AppGap.lg),
          ],
          if (_serverStatus != null) _buildServerStatusBar(),
          const SizedBox(height: AppGap.lg),
          Wrap(
            spacing: AppGap.sm,
            runSpacing: AppGap.sm,
            children: [
              AppMetricCard(
                label: "补丁索引",
                value: "${_serverPatches.length}",
                icon: Icons.archive_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              AppMetricCard(
                label: "缺少 AppID",
                value: "$missingAppIds",
                icon: Icons.warning_amber,
                color: missingAppIds > 0 ? Colors.orange : Colors.green,
              ),
              AppMetricCard(
                label: "待配置规则",
                value: "$pendingRules",
                icon: Icons.pending_actions_outlined,
                color: pendingRules > 0 ? Colors.orange : Colors.green,
              ),
            ],
          ),
          const SizedBox(height: AppGap.lg),
          Text(
            "服务端负责扫描补丁、匹配 AppID、配置注入规则；客户端只负责选择本地库并注入。",
            style: AppText.caption
                .copyWith(color: hintColor(context), height: 1.5),
          ),
        ],
      ),
    );
  }

  Widget _buildServerResultPanel(bool stacked) {
    Widget area({required Widget child}) => stacked ? child : Expanded(child: child);
    final query = _serverQuery.trim().toLowerCase();
    final patches = query.isEmpty
        ? _serverPatches
        : _serverPatches.where((p) => _serverPatchHit(p, query)).toList();
    return AppSurface(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
            child: _resultsHeading('补丁配置', _buildSearchField(
                        controller: _serverSearchCtrl,
                        hint: "搜索补丁 / AppID",
                        onChanged: (value) =>
                            _update(() => _serverQuery = value),
                      ), _serverLoaded ? AppStatusPill(
                    icon: Icons.inventory_2_outlined,
                    label: "${_serverPatches.length} 个补丁",
                    color: Theme.of(context).colorScheme.primary,
                  ) : null),
          ),
          Divider(height: 1, color: cardBorder(context)),
          if (_isAdmin) AgentScanProgress(api:context.read<GameProvider>().api, kind:'patch',showCompleted:false),
          PatchTaskProgress(api:context.read<GameProvider>().api,admin:_isAdmin),
          if (_serverLoading && _serverPatches.isEmpty)
            area(child: const PagePending(label: '正在读取补丁配置'))
          else if (_serverPatches.isEmpty)
            area(
              child: Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.archive_outlined,
                      size: 48, color: placeholderIcon(context)),
                  const SizedBox(height: 12),
                  Text("无补丁索引",
                      style: AppText.bodyMedium
                          .copyWith(color: hintColor(context))),
                  const SizedBox(height: 4),
                  Text("点击“扫描补丁”索引服务端补丁文件",
                      style: AppText.bodySmall
                          .copyWith(color: hintColor(context))),
                ]),
              ),
            )
          else if (patches.isEmpty)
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
                absorbing: _serverLoading,
                child: SingleChildScrollView(
                physics: stacked ? const NeverScrollableScrollPhysics() : null,
                controller: _serverListCtrl,
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: patches.map((p) => _serverPatchCard(p)).toList(),
                ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildServerStatusBar() {
    return AppSurface(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Text(_serverStatus!,
          style: AppText.bodySmall.copyWith(color: subTextColor(context))),
    );
  }

  Widget _patchDetailRow(String label, String? value) {
    final text = (value == null || value.trim().isEmpty) ? "—" : value.trim();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(
          width: 72,
          child: Text(label,
              style: AppText.caption.copyWith(color: hintColor(context))),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: SelectableText(text,
              style: AppText.bodySmall.copyWith(
                  color: text == "—" ? hintColor(context) : null)),
        ),
      ]),
    );
  }

  Widget _serverPatchCard(Map<String, dynamic> p) {
    final file = (p["file"] ?? "").toString();
    final displayFile = (p["display_file"] ?? file).toString();
    final lookupKey = (p["lookup_key"] ?? p["patch_id"] ?? file).toString();
    final cardKey = lookupKey.isEmpty
        ? null
        : _serverCardKeys.putIfAbsent(lookupKey, () => GlobalKey());
    final highlighted = lookupKey.isNotEmpty && _highlightKey == lookupKey;
    final label = (p["label"] ?? "").toString();
    final displayName = (p["display_name"] ?? "").toString();
    final steamName = (p["game_name"] ?? "").toString();
    final ptype = (p["type"] ?? "misc").toString();
    final patchDir = (p["patch_dir"] ?? "").toString();
    final targetDir = (p["target_dir"] ?? "").toString();
    final appId = (p["app_id"] ?? "").toString();
    final manifestStatus = (p["manifest_status"] ?? "pending").toString();
    final analysisMode = (p["analysis_mode"] ?? "auto").toString();
    final locked = _lockedOverrides[lookupKey] ?? p["locked"] == true;
    final manualRules = analysisMode == "manual";
    final expanded = _expandedKeys.contains(lookupKey);
    final size = int.tryParse((p["size"] ?? "").toString()) ?? 0;
    final sourcePath = (p["source_path"] ?? file).toString();
    final sourceType = (p["source_type"] ?? "local").toString();
    final sourceId = (p["source_id"] ?? "").toString();
    final updatedAtRaw = (p["manifest_updated_at"] ?? "").toString();
    final updatedAt = updatedAtRaw.isEmpty
        ? ""
        : updatedAtRaw.replaceFirst("T", " ").split(".").first;
    final hasAppId = appId.isNotEmpty && appId != "None" && appId != "null";
    final badges = <Widget>[
      _typeBadge(ptype),
      _manifestBadge(manifestStatus, manualRules: manualRules),
      if (locked)
        const AppStatusPill(
          icon: Icons.lock_rounded,
          label: "已锁定",
          color: Colors.amber,
        ),
    ];
    final actions = <Widget>[
      if (_isAdmin) ...[
      _patchRowAction(
        icon: locked ? Icons.lock_rounded : Icons.lock_open_rounded,
        tooltip: locked ? "已锁定元数据，点击解锁" : "锁定元数据（自动扫描不再修改）",
        active: locked,
        activeColor: Colors.amber[700],
        onPressed: () => _togglePatchLock(lookupKey, !locked),
      ),
      Container(
        width: 1,
        height: 22,
        margin: const EdgeInsets.symmetric(horizontal: 3),
        color: cardBorder(context),
      ),
      _patchRowAction(
        icon: Icons.edit_outlined,
        tooltip: "编辑元数据",
        onPressed: () => _showEditDialog(PatchMatch(
            appId: appId,
            gameName: displayName.isNotEmpty
                ? displayName
                : (label.isNotEmpty ? label : displayFile.split("/").last),
            steamName: steamName,
            installDir: "",
            patchAvailable: true,
            patchLookupKey: lookupKey,
            patchFilename: file,
            patchDir: patchDir,
            targetDir: targetDir,
            label: label,
            type: ptype,
            analysisMode: analysisMode,
            manifestStatus: manifestStatus,
            manifestReady: manifestStatus == "confirmed")),
      ),
      ],
    ];

    return AppSurface(
      key: cardKey,
      margin: const EdgeInsets.only(bottom: 8),
      padding: EdgeInsets.zero,
      radius: AppRadius.md,
      border: highlighted
          ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2)
          : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _update(() {
          if (expanded) {
            _expandedKeys.remove(lookupKey);
          } else {
            _expandedKeys.add(lookupKey);
          }
        }),
        child: Padding(
          padding: const EdgeInsets.all(14),
          // Wide rows group the badges with the buttons; narrow rows keep the
          // badges next to the title so the action group stays one control.
          child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LayoutBuilder(builder: (context, constraints) {
        final groupBadges = constraints.maxWidth >= 760;
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
                color: hasAppId
                    ? Colors.blue.withValues(alpha: 0.1)
                    : Colors.orange.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10)),
            child: Icon(hasAppId ? Icons.videogame_asset : Icons.archive,
                size: 20,
                color: hasAppId ? Colors.blue[400] : Colors.orange[400])),
        const SizedBox(width: 12),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
                child: Text(
                    displayName.isNotEmpty
                        ? displayName
                        : (label.isNotEmpty
                            ? label
                            : displayFile.split("/").last),
                    style: AppText.bodyMedium
                        .copyWith(fontWeight: FontWeight.w600),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis)),
            if (!groupBadges)
              for (final badge in badges)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: badge,
                ),
          ]),
          const SizedBox(height: 4),
          Row(children: [
            if (hasAppId) ...[
              _appIdChip(appId),
              const SizedBox(width: 6)
            ] else ...[
              Icon(Icons.warning_amber, size: 12, color: Colors.orange[300]),
              const SizedBox(width: 2),
              Text("无 AppID",
                  style: AppText.caption.copyWith(color: Colors.orange[300])),
              const SizedBox(width: 6)
            ],
            Expanded(
                child: Text(displayFile,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.caption
                        .copyWith(color: hintColor(context), fontSize: 10))),
          ]),
        ])),
        Icon(expanded ? Icons.expand_less : Icons.expand_more,
            size: 20, color: hintColor(context)),
        const SizedBox(width: 4),
        const SizedBox(width: AppGap.sm),
        if (groupBadges || actions.isNotEmpty)
          Container(
          decoration: BoxDecoration(
            color: cardBg(context).withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: cardBorder(context)),
          ),
          padding: const EdgeInsets.all(2),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (groupBadges) ...[
              Padding(
                padding: const EdgeInsets.only(left: 6, right: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < badges.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      badges[i],
                    ],
                  ],
                ),
              ),
              if (actions.isNotEmpty)
                Container(
                  width: 1,
                  height: 30,
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  color: cardBorder(context),
                ),
            ],
            ...actions,
          ]),
        ),
        ]);
                }),
                if (expanded) ...[
                  const SizedBox(height: 12),
                  Divider(height: 1, color: cardBorder(context)),
                  const SizedBox(height: 10),
                  _patchDetailRow("Steam AppID", appId),
                  _patchDetailRow("游戏名称", steamName),
                  _patchDetailRow("文件大小", size > 0 ? formatPatchSize(size) : ""),
                  _patchDetailRow(
                      "注入规则",
                      (patchDir.isNotEmpty || targetDir.isNotEmpty)
                          ? "${patchDir.isEmpty ? "." : patchDir} → ${targetDir.isEmpty ? "." : targetDir}"
                          : ""),
                  _patchDetailRow("文件位置", sourcePath),
                  _patchDetailRow("来源",
                      sourceType == "openlist" ? "OpenList #$sourceId" : "本地"),
                  _patchDetailRow("分析模式", manualRules ? "手动规则" : "自动分析"),
                  _patchDetailRow("规则更新", updatedAt),
                ],
              ]),
        ),
      ),
    );
  }

  // ── Edit dialog ──
}
