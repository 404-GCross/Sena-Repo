part of '../game_detail_screen.dart';

extension _InstallOptions on _GameDetailScreenState {
  String _installRelative(GameDetail game, GameVersion version, DownloadLayout layout) {
    final folder = game.folderPath.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
    return downloadRelativeTarget(layout, filename: version.filename, game: game.name,
      company: game.companyName ?? '', libraryPath: version.libraryRelativePath,
      insideGameFolder: folder.isNotEmpty && version.filePath.replaceAll('\\', '/').startsWith('$folder/'));
  }

  Future<void> _showDownloadDialog(GameDetail game) async {
    if (game.versions.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    final defaultDir = prefs.getString("local_download_dir") ?? "";
    final layout = await DownloadLayout.load();
    var selectedVersion = game.versions.first;
    var targetDir = defaultDir;
    if (!mounted) return;

    final v = await showAppDialog<GameVersion>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          return AlertDialog(
            scrollable: true,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
            contentPadding: const EdgeInsets.fromLTRB(22, 16, 22, 8),
            actionsPadding: const EdgeInsets.fromLTRB(22, 0, 22, 18),
            title: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Icon(
                    Icons.download_outlined,
                    size: 20,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "下载游戏",
                        style: AppText.title.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        "选择下载版本与安装目录",
                        style: AppText.caption.copyWith(
                          color: hintColor(context),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (game.versions.length > 1) ...[
                    _managerVersionSelector(
                      versions: game.versions,
                      selected: selectedVersion,
                      disabled: false,
                      onChanged: (version) {
                        setDialogState(() {
                          selectedVersion = version;
                        });
                      },
                    ),
                    const SizedBox(height: 12),
                  ],
                  _managerPayloadSummary(game, selectedVersion),
                  const SizedBox(height: 12),
                  _downloadDirSelector(
                    directory: targetDir,
                    isDefault: targetDir == defaultDir,
                    onChanged: () async {
                      final picked = await FilePicker.platform.getDirectoryPath(
                        dialogTitle: "选择安装目录",
                      );
                      if (picked == null || picked.isEmpty) return;
                      setDialogState(() {
                        targetDir = picked;
                      });
                    },
                  ),
                  const SizedBox(height: 8),
                  SelectableText('保存到：${targetDir.isEmpty ? '所选目录' : targetDir}${Platform.pathSeparator}${_installRelative(game, selectedVersion, layout).replaceAll('/', Platform.pathSeparator)}',
                    style: AppText.bodySmall),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text("取消"),
              ),
              FilledButton.icon(
                onPressed: () => Navigator.pop(dialogContext, selectedVersion),
                icon: const Icon(Icons.download, size: 18),
                label: const Text("开始下载"),
              ),
            ],
          );
        },
      ),
    );
    if (v == null || !mounted) return;
    await _startDownload(game, v, targetDir: targetDir, relative: _installRelative(game, v, layout));
  }

  Future<void> _showManagerInstallDialog(GameDetail game) async {
    if (game.versions.isEmpty) {
      _showDialog(context, "提示", "暂无可推送的下载版本");
      return;
    }

    GameVersion selectedVersion = game.versions.first;
    String? runningTarget;
    String? errorText;

    await showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final isBusy = runningTarget != null;

          Future<void> pushToManager(String target) async {
            if (isBusy) return;
            final version = selectedVersion;

            setDialogState(() {
              runningTarget = target;
              errorText = null;
            });

            try {
              LoggerService().info(
                "manager push started: target=$target gameId=${game.id} versionId=${version.id}",
              );
              final link = await _api.createManagerInstallLink(
                gameId: game.id,
                versionId: version.id,
                target: target,
              );
              await ManagerInstallService.openInstallUrl(link.installUrl);
              LoggerService().info(
                "manager push opened: target=$target gameId=${game.id} versionId=${version.id} file=${link.fileName} archive=${link.archiveFormat}",
              );
      if (!mounted || !dialogContext.mounted) return;
      Navigator.of(dialogContext).pop();
              _showDialog(
                context,
                "已发起推送",
                "已打开 ${_managerDisplayName(target)}，下载和入库由目标管理器继续处理。",
              );
            } catch (e, stackTrace) {
              LoggerService().error(
                "manager push failed: target=$target gameId=${game.id} versionId=${version.id}",
                e,
                stackTrace,
              );
              if (!mounted) return;
              setDialogState(() {
                runningTarget = null;
                errorText = _cleanErrorMessage(e);
              });
            }
          }

          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            titlePadding: const EdgeInsets.fromLTRB(22, 20, 22, 0),
            contentPadding: const EdgeInsets.fromLTRB(22, 16, 22, 8),
            actionsPadding: const EdgeInsets.fromLTRB(22, 0, 22, 18),
            title: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  child: Icon(
                    Icons.send_outlined,
                    size: 20,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "推送到管理器下载",
                        style: AppText.title.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        "先选择版本，再选择目标管理器",
                        style: AppText.caption.copyWith(
                          color: hintColor(context),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (game.versions.length > 1) ...[
                    _managerVersionSelector(
                      versions: game.versions,
                      selected: selectedVersion,
                      disabled: isBusy,
                      onChanged: (version) {
                        setDialogState(() {
                          selectedVersion = version;
                          errorText = null;
                        });
                      },
                    ),
                    const SizedBox(height: 12),
                  ],
                  _managerPayloadSummary(game, selectedVersion),
                  const SizedBox(height: 14),
                  _managerInstallOption(
                    name: "LunaBox",
                    description: "通过 lunabox://install 打开，后续刮削由 LunaBox 完成。",
                    assetPath: "assets/manager_icons/lunabox.png",
                    loading: runningTarget == "lunabox",
                    disabled: isBusy && runningTarget != "lunabox",
                    onTap: () => pushToManager("lunabox"),
                  ),
                  const SizedBox(height: 10),
                  _managerInstallOption(
                    name: "ReinaManager",
                    description: "通过 reinamanager://install 打开，已有元数据 ID 会随请求传递。",
                    assetPath: "assets/manager_icons/reinamanager.png",
                    loading: runningTarget == "reinamanager",
                    disabled: isBusy && runningTarget != "reinamanager",
                    onTap: () => pushToManager("reinamanager"),
                  ),
                  if (errorText != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(
                          color: Colors.red.withValues(alpha: 0.18),
                        ),
                      ),
                      child: Text(
                        errorText!,
                        style: AppText.bodySmall.copyWith(color: Colors.red),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: isBusy ? null : () => Navigator.pop(dialogContext),
                child: const Text("取消"),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _managerPayloadSummary(GameDetail game, GameVersion version) {
    final ids = <Widget>[
      if ((game.bangumiId ?? "").trim().isNotEmpty)
        _managerMetaChip("BGM", game.bangumiId!.trim()),
      if ((game.vndbId ?? "").trim().isNotEmpty)
        _managerMetaChip("VNDB", game.vndbId!.trim()),
      if ((game.steamId ?? "").trim().isNotEmpty)
        _managerMetaChip("Steam", game.steamId!.trim()),
    ];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: cardBorder(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            game.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppText.bodyMedium.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          Text(
            version.filename,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppText.label.copyWith(color: subTextColor(context)),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _managerMetaChip("大小", _formatSize(version.fileSize)),
              _managerMetaChip("平台", version.platform),
              if (ids.isNotEmpty) ...ids,
            ],
          ),
        ],
      ),
    );
  }

  Widget _managerVersionSelector({
    required List<GameVersion> versions,
    required GameVersion selected,
    required bool disabled,
    required ValueChanged<GameVersion> onChanged,
  }) {
    return DropdownButtonFormField<GameVersion>(
      initialValue: selected,
      isExpanded: true,
      onChanged: disabled
          ? null
          : (version) {
              if (version != null) onChanged(version);
            },
      decoration: InputDecoration(
        labelText: "选择下载版本",
        prefixIcon: const Icon(Icons.folder_zip_outlined, size: 20),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: cardBorder(context)),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      ),
      items: versions
          .map(
            (version) => DropdownMenuItem<GameVersion>(
              value: version,
              child: Text(
                "${version.platform} · ${version.filename} · ${_formatSize(version.fileSize)}",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
          .toList(),
    );
  }

  Widget _downloadDirSelector({
    required String directory,
    required bool isDefault,
    required VoidCallback onChanged,
  }) {
    final hasDir = directory.trim().isNotEmpty;
    final theme = Theme.of(context);
    final radius = BorderRadius.circular(AppRadius.md);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Clip the ink, not the floating label above the outline.
        Material(
          color: theme.inputDecorationTheme.fillColor ?? theme.colorScheme.surface,
          borderRadius: radius,
          child: InkWell(
            borderRadius: radius,
            onTap: onChanged,
            child: InputDecorator(
              decoration: InputDecoration(
                filled: false,
                labelText: "安装目录",
                prefixIcon: const Icon(Icons.folder_outlined, size: 20),
                suffixIcon: TextButton(
                  onPressed: onChanged,
                  child: const Text("更改"),
                ),
                border: OutlineInputBorder(borderRadius: radius),
                enabledBorder: OutlineInputBorder(
                  borderRadius: radius,
                  borderSide: BorderSide(color: cardBorder(context)),
                ),
                contentPadding: const EdgeInsets.all(12),
              ),
              child: Text(
                hasDir ? directory : "未设置，点击「更改」选择目录",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.label.copyWith(
                  color: hasDir ? subTextColor(context) : hintColor(context),
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          child: Text(
            isDefault ? "默认使用设置中的游戏下载目录" : "仅本次下载",
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _managerMetaChip(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: Theme.of(context)
            .colorScheme
            .surfaceContainerHighest
            .withValues(alpha: 0.58),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        "$label: $value",
        style: AppText.caption.copyWith(
          color: subTextColor(context),
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _managerInstallOption({
    required String name,
    required String description,
    required String assetPath,
    required bool loading,
    required bool disabled,
    required VoidCallback onTap,
  }) {
    final cs = Theme.of(context).colorScheme;
    final fg = disabled ? hintColor(context) : cs.onSurface;
    return Material(
      color: disabled
          ? cs.surfaceContainerHighest.withValues(alpha: 0.32)
          : cardBg(context),
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: disabled || loading ? null : onTap,
        child: Container(
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: disabled
                  ? cardBorder(context).withValues(alpha: 0.58)
                  : cs.primary.withValues(alpha: 0.18),
            ),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.sm),
                child: Image.asset(
                  assetPath,
                  width: 42,
                  height: 42,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(
                    width: 42,
                    height: 42,
                    color: cs.primary.withValues(alpha: 0.12),
                    child: Icon(Icons.apps_outlined, color: cs.primary),
                  ),
                ),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: AppText.bodyMedium.copyWith(
                        color: fg,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.caption.copyWith(
                        color: disabled
                            ? hintColor(context)
                            : subTextColor(context),
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              if (loading)
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  disabled ? Icons.info_outline : Icons.open_in_new_outlined,
                  size: 20,
                  color: disabled ? hintColor(context) : cs.primary,
                ),
            ],
          ),
        ),
      ),
    );
  }

  String _managerDisplayName(String target) =>
      target == "reinamanager" ? "ReinaManager" : "LunaBox";

  String _cleanErrorMessage(Object error) {
    final message = error.toString().trim();
    return message
        .replaceFirst(RegExp(r"^Exception:\s*"), "")
        .replaceFirst(RegExp(r"^HttpException:\s*"), "");
  }

  Future<void> _startDownload(
    GameDetail game,
    GameVersion v, {
    String? targetDir,
    String? relative,
  }) async {
    final picked = targetDir?.trim() ?? "";
    final dlDir = picked.isNotEmpty
        ? picked
        : await LocalDirs.ensureDownloadDir(context);
    if (dlDir == null || dlDir.isEmpty || !mounted) return;
    final installRelative = relative ?? _installRelative(game, v, await DownloadLayout.load());
    if (!mounted) return;

    // On Android: check storage permission before starting download
    if (Platform.isAndroid &&
        DownloadService().needsStoragePermission(dlDir)) {
      final granted = await DownloadService().checkStoragePermissionGranted();
      if (!granted && mounted) {
        // Save pending download so we can retry after permission granted
        _pendingGame = game;
        _pendingVersion = v;
        _pendingTargetDir = dlDir;
        _pendingRelative = installRelative;
        await _showStoragePermissionDialog();
        return;
      }
    }

    final downloadApi = _api;
    final downloadOrigin = downloadApi.baseUrl;
    final downloadToken = downloadApi.accessToken;
    final downloadUserId = downloadApi.cachedUserId;
    late final DownloadLink link;
    try {
      link = await downloadApi.createDownloadLink(
        gameId: game.id,
        versionId: v.id,
      );
      if (link.url.isEmpty) throw Exception("服务器返回的下载链接为空");
    } catch (e, stackTrace) {
      LoggerService().warn("create signed download link failed", e, stackTrace);
      if (mounted) _showDialog(context, "下载失败", _cleanErrorMessage(e));
      return;
    }
    if (!mounted) return;
    // Build cover and background URLs from scraped metadata
    String? coverUrl;
    String? bgUrl;
    if (game.coverPath != null && game.coverPath!.isNotEmpty) {
      final name = game.coverPath!.split(RegExp(r'[/\\]')).last;
      coverUrl = "$_baseUrl/api/files/covers/$name";
    }
    if (game.bgPath != null && game.bgPath!.isNotEmpty) {
      final name = game.bgPath!.split(RegExp(r'[/\\]')).last;
      bgUrl = "$_baseUrl/api/files/backgrounds/$name";
    }
    final task = DownloadService().startDownload(
      serverBaseUrl: downloadOrigin,
      authToken: downloadToken,
      authUserId: downloadUserId,
      gameId: game.id,
      versionId: v.id,
      fileName: v.filename,
      downloadUrl: link.url,
      expiresAt: link.expiresAt,
      expectedSha256: link.sha256,
      gameName: game.name,
      companyName: game.companyName ?? "",
      sourceType: v.sourceType,
      coverUrl: coverUrl,
      bgUrl: bgUrl,
      extractPassword: v.extractPassword,
      targetDir: dlDir,
      installRelative: installRelative,
      expectedBytes: v.fileSize,
    );
    if (mounted) {
      showAppDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => GameDownloadProgressDialog(task: task),
      );
    }
  }

  Future<void> _showStoragePermissionDialog() async {
    await showAppDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.folder_off, size: 32, color: Colors.orange[300]),
        title: const Text("需要存储权限"),
        content: const Text(
          "Android 11+ 解压游戏到共享存储需要「所有文件访问」权限，否则会解压失败。\n\n"
          "点击下方按钮跳转系统设置，开启权限后返回应用将自动继续下载。",
        ),
        actions: [
          OutlinedButton.icon(
            onPressed: () async {
              Navigator.pop(ctx);
              await DownloadService().openStoragePermissionSettings();
              // Result auto-detected via WidgetsBindingObserver when app resumes
            },
            icon: const Icon(Icons.settings, size: 16),
            label: const Text("前往设置"),
          ),
          FilledButton(
            onPressed: () {
              _pendingGame = null;
              _pendingVersion = null;
              _pendingTargetDir = null;
              Navigator.pop(ctx);
            },
            child: const Text("取消"),
          ),
        ],
      ),
    );
  }
}
