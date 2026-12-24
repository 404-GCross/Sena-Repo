part of '../steam_patch_screen.dart';

class _PatchManifestDialogResult {
  final bool saved;
  final bool inject;
  final String patchDir;
  final String targetDir;

  const _PatchManifestDialogResult({
    required this.saved,
    required this.inject,
    required this.patchDir,
    required this.targetDir,
  });
}

class _PatchTreeDialog extends StatefulWidget {
  final bool manualEntry;
  final dynamic api;
  final PatchMatch match;
  final String? installPath;
  final bool embedded;

  const _PatchTreeDialog({
    super.key,
    required this.api,
    required this.match,
    this.installPath,
    this.embedded = false,
    this.manualEntry = false,
  });

  @override
  State<_PatchTreeDialog> createState() => _PatchTreeDialogState();
}

class _PatchTreeDialogState extends State<_PatchTreeDialog> {
  String? _sourceError, _targetError;
  bool validateDirectories() {
    String? invalid(String value) {
      if (value.isEmpty) return null;
      try { safeArchiveRelativePath(value); return null; } on ArchiveSafetyException { return '请填写安全的相对目录，不要使用绝对路径或上级跳转。'; }
    }
    setState(() { _sourceError = invalid(patchDirValue); _targetError = invalid(targetDirValue); });
    return _sourceError == null && _targetError == null;
  }
  final _patchDir = TextEditingController();
  final _targetDir = TextEditingController();
  Map<String, dynamic>? _data;
  String? _error;
  bool _loading = true;
  bool _saving = false;

  bool get _manualRules => widget.manualEntry || widget.match.analysisMode == "manual";

  bool get _canSave => !_loading && !_saving && (_manualRules || _data != null);

  String get patchDirValue => _patchDir.text.trim();

  String get targetDirValue => _targetDir.text.trim();

  @override
  void initState() {
    super.initState();
    _patchDir.text = widget.match.patchDir ?? "";
    _targetDir.text = widget.match.targetDir ?? "";
    if (_manualRules) {
      _loading = false;
    } else {
      _loadTree();
    }
  }

  @override
  void dispose() {
    _patchDir.dispose();
    _targetDir.dispose();
    super.dispose();
  }

  Future<void> _loadTree() async {
    if (_manualRules) {
      setState(() {
        _loading = false;
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = await SteamService.getPatchTree(
        widget.api,
        appId: widget.match.appId,
        file: widget.match.patchFilename,
        lookupKey: widget.match.patchLookupKey,
      );
      final recommended = Map<String, dynamic>.from(
        (data["recommended"] as Map?) ?? const {},
      );
      final currentPatchDir = (data["patch_dir"] ?? widget.match.patchDir ?? "").toString();
      final currentTargetDir = (data["target_dir"] ?? widget.match.targetDir ?? "").toString();
      if (_patchDir.text.trim().isEmpty) {
        _patchDir.text = currentPatchDir.isNotEmpty
            ? currentPatchDir
            : (recommended["patch_dir"] ?? "").toString();
      }
      if (_targetDir.text.trim().isEmpty) {
        _targetDir.text = currentTargetDir.isNotEmpty
            ? currentTargetDir
            : (recommended["target_dir"] ?? "").toString();
      }
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = "$e";
        _loading = false;
      });
    }
  }

  Future<void> _save({required bool inject}) async {
    setState(() => _saving = true);
    try {
      final patchDir = _patchDir.text.trim().replaceAll(RegExp(r"^/+|/+$"), "");
      final targetDir = _targetDir.text.trim().replaceAll(RegExp(r"^/+|/+$"), "");
      await SteamService.updatePatchManifest(
        api: widget.api,
        appId: widget.match.appId,
        file: widget.match.patchFilename,
        lookupKey: widget.match.patchLookupKey,
        patchDir: patchDir,
        targetDir: targetDir,
      );
      if (!mounted) return;
      Navigator.pop(
        context,
        _PatchManifestDialogResult(
          saved: true,
          inject: inject,
          patchDir: patchDir,
          targetDir: targetDir,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = "保存失败: $e";
      });
    }
  }

  List<Map<String, dynamic>> get _tree => ((_data?["tree"] as List?) ?? const [])
      .whereType<Map>()
      .map((item) => Map<String, dynamic>.from(item))
      .toList();

  List<Map<String, dynamic>> get _risks => ((_data?["risks"] as List?) ?? const [])
      .whereType<Map>()
      .map((item) => Map<String, dynamic>.from(item))
      .toList();

  void _usePatchDir(String path) {
    setState(() {
      _patchDir.text = path.trim().replaceAll(RegExp(r"^/+|/+$"), "");
    });
  }

  Future<void> _pickTargetDir() async {
    final installPath = widget.installPath;
    if (installPath == null || installPath.isEmpty) return;
    final selected = await showAppDialog<String>(
      context: context,
      builder: (context) => _TargetDirectoryPickerDialog(
        rootPath: installPath,
        currentPath: _targetDir.text.trim(),
      ),
    );
    if (selected == null || !mounted) return;
    setState(() {
      _targetDir.text = selected;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded && widget.manualEntry) return _directoryFields();
    if (widget.embedded) {
      return _buildBody(context);
    }
    final cs = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = size.width > 1080 ? 1020.0 : size.width - 32;
    final height = size.height > 760 ? 700.0 : size.height - 32;
    final filename = widget.match.patchFilename?.split("/").last ?? widget.match.gameName;
    final title = _manualRules ? "配置注入规则" : "目录树 / 规则";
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
                    Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(AppRadius.md),
                      ),
                      child: Icon(
                        _manualRules ? Icons.rule_folder_outlined : Icons.account_tree_outlined,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: AppGap.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: AppText.headline),
                          const SizedBox(height: 4),
                          Text(
                            filename,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.bodySmall.copyWith(color: hintColor(context)),
                          ),
                        ],
                      ),
                    ),
                    if (_manualRules)
                      AppStatusPill(
                        icon: Icons.edit_note_rounded,
                        label: "手动规则",
                        color: cs.primary,
                      )
                    else if (_data != null)
                      AppStatusPill(
                        icon: Icons.inventory_2_outlined,
                        label: "${_data!["file_count"] ?? 0} 文件",
                        color: cs.primary,
                      ),
                  ],
                ),
              ),
              Divider(height: 1, color: cardBorder(context)),
              Expanded(child: _buildBody(context)),
              Divider(height: 1, color: cardBorder(context)),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    AppActionButton(
                      icon: Icons.close_rounded,
                      label: "关闭",
                      color: hintColor(context),
                      onPressed: _saving ? null : () => Navigator.pop(context),
                    ),
                    const SizedBox(width: AppGap.sm),
                    AppActionButton(
                      icon: Icons.save_outlined,
                      label: "保存规则",
                      busy: _saving,
                      onPressed: _canSave ? () => _save(inject: false) : null,
                    ),
                    if (widget.installPath != null) ...[
                      const SizedBox(width: AppGap.sm),
                      AppActionButton(
                        icon: Icons.auto_fix_high,
                        label: "保存并注入",
                        filled: true,
                        busy: _saving,
                        onPressed: _canSave ? () => _save(inject: true) : null,
                      ),
                    ],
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
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && !_manualRules) {
      return Center(
        child: AppSurface(
          padding: const EdgeInsets.all(AppGap.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, color: Colors.red[400], size: 34),
              const SizedBox(height: AppGap.md),
              const Text("结构扫描失败", style: AppText.title),
              const SizedBox(height: AppGap.sm),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: AppText.bodySmall.copyWith(color: hintColor(context), height: 1.4),
                ),
              ),
              const SizedBox(height: AppGap.md),
              AppActionButton(
                icon: Icons.refresh_rounded,
                label: "重试扫描",
                filled: true,
                onPressed: _loadTree,
              ),
            ],
          ),
        ),
      );
    }
    if (_manualRules) {
      return LayoutBuilder(
        builder: (context, constraints) {
          return ListView(
            padding: const EdgeInsets.all(18),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: Column(
                    children: [
                      _buildManualRuleNotice(context),
                      const SizedBox(height: AppGap.md),
                      _buildManifestPanel(context),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 860;
        final tree = _buildTreePanel(context);
        final manifest = _buildManifestPanel(context);
        if (!wide) {
          return ListView(
            padding: const EdgeInsets.all(18),
            children: [
              SizedBox(height: 360, child: tree),
              const SizedBox(height: AppGap.md),
              manifest,
            ],
          );
        }
        return Padding(
          padding: const EdgeInsets.all(18),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: tree),
              const SizedBox(width: AppGap.md),
              SizedBox(width: 340, child: manifest),
            ],
          ),
        );
      },
    );
  }

  Widget _buildManualRuleNotice(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AppSurface(
      padding: const EdgeInsets.all(14),
      color: cs.primary.withValues(alpha: 0.08),
      border: Border.all(color: cs.primary.withValues(alpha: 0.18)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.cloud_off_outlined, size: 20, color: cs.primary),
          const SizedBox(width: AppGap.sm),
          Expanded(
            child: Text(
              "手动规则模式不会下载或探测远程压缩包。适合 OpenList / 网盘补丁库：按补丁说明填写补丁源目录和目标子目录；目标子目录留空表示游戏根目录。",
              style: AppText.bodySmall.copyWith(
                color: subTextColor(context),
                height: 1.45,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTreePanel(BuildContext context) {
    return AppSurface(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: Row(
              children: [
                const Text("压缩包目录树", style: AppText.title),
                const Spacer(),
                AppStatusPill(
                  icon: Icons.storage_rounded,
                  label: _formatPatchBytes(int.tryParse((_data?["total_uncompressed_size"] ?? 0).toString()) ?? 0),
                  color: Theme.of(context).colorScheme.primary,
                ),
              ],
            ),
          ),
          Divider(height: 1, color: cardBorder(context)),
          Expanded(
            child: _tree.isEmpty
                ? Center(
                    child: Text(
                      "没有读取到目录项",
                      style: AppText.bodySmall.copyWith(color: hintColor(context)),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _tree.length,
                    itemBuilder: (context, index) => _PatchTreeNodeRow(
                      node: _tree[index],
                      selectedPath: _patchDir.text.trim(),
                      onSelectDirectory: _usePatchDir,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildManifestPanel(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final recommended = _manualRules
        ? const <String, dynamic>{}
        : Map<String, dynamic>.from((_data?["recommended"] as Map?) ?? const {});
    final recommendedPatchDir = (recommended["patch_dir"] ?? "").toString();
    return AppSurface(
      padding: const EdgeInsets.all(16),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.rule_rounded, color: cs.primary),
                const SizedBox(width: AppGap.sm),
                const Text("注入规则", style: AppText.title),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: AppGap.md),
              AppSurface(
                padding: const EdgeInsets.all(12),
                color: Colors.red.withValues(alpha: 0.08),
                border: Border.all(color: Colors.red.withValues(alpha: 0.22)),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline_rounded, size: 18, color: Colors.red[700]),
                    const SizedBox(width: AppGap.sm),
                    Expanded(
                      child: Text(
                        _error!,
                        style: AppText.bodySmall.copyWith(color: Colors.red[800], height: 1.35),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: AppGap.md),
            if (recommendedPatchDir.isNotEmpty)
              AppSurface(
                padding: const EdgeInsets.all(12),
                color: Colors.orange.withValues(alpha: 0.08),
                border: Border.all(color: Colors.orange.withValues(alpha: 0.22)),
                child: Row(
                  children: [
                    Icon(Icons.auto_awesome_rounded, size: 18, color: Colors.orange[700]),
                    const SizedBox(width: AppGap.sm),
                    Expanded(
                      child: Text(
                        "推荐补丁源目录：$recommendedPatchDir",
                        style: AppText.bodySmall.copyWith(color: Colors.orange[800], fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: AppGap.sm),
                    TextButton(
                      onPressed: () => _usePatchDir(recommendedPatchDir),
                      child: const Text("应用"),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: AppGap.md),
            _directoryFields(),
            if (widget.installPath != null) ...[
              const SizedBox(height: AppGap.md),
              AppSurface(
                padding: const EdgeInsets.all(12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.folder_open_rounded, size: 18, color: hintColor(context)),
                    const SizedBox(width: AppGap.sm),
                    Expanded(
                      child: Text(
                        widget.installPath!,
                        style: AppText.caption.copyWith(color: hintColor(context), height: 1.35),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (_risks.isNotEmpty) ...[
              const SizedBox(height: AppGap.lg),
              Text("扫描提示", style: AppText.bodyMedium.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: AppGap.sm),
              ..._risks.map((risk) => _PatchRiskTile(risk: risk)),
            ],
          ],
        ),
      ),
    );
  }
  Widget _directoryFields() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    TextField(controller: _patchDir, decoration: InputDecoration(
      labelText: '补丁源目录', floatingLabelBehavior: FloatingLabelBehavior.always,
      hintText: '留空表示压缩包根目录', errorText: _sourceError, errorMaxLines: 3)),
    const SizedBox(height: AppGap.lg),
    TextField(controller: _targetDir, decoration: InputDecoration(
      labelText: '游戏内目标目录', floatingLabelBehavior: FloatingLabelBehavior.always,
      hintText: '留空表示游戏根目录', errorText: _targetError, errorMaxLines: 3,
      suffixIcon: widget.installPath == null ? null : IconButton(tooltip: '从游戏目录选择',
        icon: const Icon(Icons.folder_open_rounded), onPressed: _pickTargetDir))),
    if (widget.manualEntry) Padding(padding: const EdgeInsets.only(top: 8),
      child: Text(widget.installPath == null ? '本地目录不可读，仍可填写相对目录。' : '填写相对目录，或从本地游戏目录中选择目标。', style: AppText.label)),
  ]);
}
