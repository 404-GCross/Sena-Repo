part of '../steam_patch_screen.dart';

class _PatchEditDialog extends StatefulWidget {
  final bool rulesOnly;
  final dynamic api;
  final PatchMatch match;
  final String? installPath;

  const _PatchEditDialog({
    required this.api,
    required this.match,
    this.installPath,
    this.rulesOnly = false,
  });

  @override
  State<_PatchEditDialog> createState() => _PatchEditDialogState();
}

class _PatchEditDialogState extends State<_PatchEditDialog> {
  final _appIdCtrl = TextEditingController();
  final _labelCtrl = TextEditingController();
  final _gameNameCtrl = TextEditingController();
  final _rulesKey = GlobalKey<_PatchTreeDialogState>();
  String _type = "misc";
  int _tabIndex = 0;
  bool _gameNameDirty = false;
  bool _saving = false;
  bool _rescraping = false;
  bool _loadingDialogOpen = false;
  bool _savedAny = false;

  @override
  void initState() {
    super.initState();
    final m = widget.match;
    if (widget.rulesOnly) _tabIndex = 1;
    _appIdCtrl.text =
        (m.appId != "null" && m.appId != "None" && m.appId.isNotEmpty)
            ? m.appId
            : "";
    _labelCtrl.text = m.label ?? "";
    _gameNameCtrl.text = m.steamName ?? "";
    _gameNameCtrl.addListener(() => _gameNameDirty = true);
    _type = m.type ?? "misc";
  }

  @override
  void dispose() {
    _appIdCtrl.dispose();
    _labelCtrl.dispose();
    _gameNameCtrl.dispose();
    super.dispose();
  }

  void _showLoadingDialog(String requestKey) {
    if (_loadingDialogOpen) return;
    _loadingDialogOpen = true;
    showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AppDialog(section: 'Steam 补丁　/　元数据', title: '正在重新刮削', showClose: false, width: 400,
          child: PatchTaskProgress(api:widget.api,admin:true,requestKey:requestKey)),
      ),
    ).then((_) => _loadingDialogOpen = false);
  }

  void _closeLoadingDialog() {
    if (!_loadingDialogOpen) return;
    _loadingDialogOpen = false;
    Navigator.of(context, rootNavigator: true).pop();
  }

  Future<void> _showResultDialog(String message, {bool error = false}) {
    return showFeedbackDialog(context, message, error: error, icon: error ? Icons.error_outline : Icons.check_circle_outline);
  }

  Future<void> _rescrape() async {
    setState(() => _rescraping = true);
    final requestKey=DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    _showLoadingDialog(requestKey);
    try {
      final m = widget.match;
      final key = SteamService.patchLookupKey(
        appId: m.appId,
        file: m.patchFilename,
        lookupKey: m.patchLookupKey,
      );
      final result =
          await SteamService.rescrapePatch(widget.api, key, preview: true,requestKey:requestKey);
      if (!mounted) return;
      _closeLoadingDialog();
      final status = (result["status"] ?? "").toString();
      if(status=='cancelled'){await _showResultDialog('任务已停止，原配置已保留');return;}
      final oldId = (result["old_app_id"] ?? "").toString();
      final newId = (result["new_app_id"] ?? "").toString();
      final name = (result["game_name"] ?? "").toString();
      final nameSource = (result["name_source"] ?? "").toString();
      String message;
      bool error = false;
      if (status == "updated") {
        if (newId.isEmpty) {
          message = "未解析到 AppID";
          error = true;
        } else if (oldId.isEmpty) {
          message = "已解析 AppID：$newId";
        } else if (oldId == newId) {
          message = "AppID 未变化：$newId";
        } else {
          message = "AppID：$oldId → $newId";
        }
        if (name.isNotEmpty) {
          final label = nameSource == "nextmoe"
              ? "NextMoe 名称"
              : nameSource == "steam"
                  ? "Steam 名称"
                  : "名称";
          message = "$message\n$label：$name";
        }
        if (newId.isNotEmpty) {
          message = "$message\n（尚未保存，点「保存元数据」后生效）";
        }
      } else if (status == "locked") {
        message = "该补丁已锁定，未做修改";
        error = true;
      } else {
        message = oldId.isNotEmpty
            ? "未找到匹配，保留原 AppID：$oldId"
            : "未找到匹配的 Steam 游戏";
        error = true;
      }
      if (newId.isNotEmpty && newId != "None") _appIdCtrl.text = newId;
      if (name.isNotEmpty) _gameNameCtrl.text = name;
      await _showResultDialog(message, error: error);
    } catch (e) {
      if (!mounted) return;
      _closeLoadingDialog();
      await _showResultDialog("刮削失败: $e", error: true);
    } finally {
      if (mounted) setState(() => _rescraping = false);
    }
  }

  Future<void> _saveMetadata() async {
    final appId = _appIdCtrl.text.trim();
    if (appId.isNotEmpty && int.tryParse(appId) == null) {
      await _showResultDialog("Steam App ID 需为数字", error: true);
      return;
    }
    setState(() => _saving = true);
    try {
      await SteamService.updatePatch(
        api: widget.api,
        appId: appId,
        file: widget.match.patchFilename,
        lookupKey: widget.match.patchLookupKey,
        label: _labelCtrl.text.trim(),
        gameName: _gameNameDirty ? _gameNameCtrl.text.trim() : null,
        type: _type,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        _savedAny = true;
      });
      await _showResultDialog("元数据已保存");
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      await _showResultDialog("保存失败: $e", error: true);
    }
  }

  Future<void> _saveManifest() async {
    final rules = _rulesKey.currentState;
    if (rules == null || !rules.validateDirectories()) return;
    final patchDir =
        rules.patchDirValue;
    final targetDir =
        rules.targetDirValue;
    setState(() => _saving = true);
    try {
      await SteamService.updatePatchManifest(
        api: widget.api,
        appId: widget.rulesOnly ? widget.match.appId : '',
        file: widget.match.patchFilename,
        lookupKey: widget.match.patchLookupKey,
        patchDir: patchDir,
        targetDir: targetDir,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        _savedAny = true;
      });
      await _showResultDialog("补丁配置已保存");
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      await _showResultDialog("保存失败: $e", error: true);
    }
  }

  Future<void> _openTargetFolder() async {
    final path = widget.installPath;
    if (path == null || path.isEmpty) return;
    try {
      final opened = await FileOpenService.openTargetFolder(path);
      if (!opened && mounted) {
        await _showResultDialog("无法打开游戏目录\n$path", error: true);
      }
    } catch (e) {
      if (mounted) {
        await _showResultDialog("无法打开游戏目录: $e", error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppDialog(section: 'Steam 补丁　/　注入规则', showClose: false, width: 560,
      title: widget.rulesOnly ? '手动配置' : '编辑补丁数据 — ${widget.match.gameName}',
      actions: [
        if (!widget.rulesOnly) Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton.icon(
              onPressed: _saving || _rescraping ? null : _rescrape,
              icon: const Icon(Icons.manage_search_rounded, size: 18),
              label: const Text("重新刮削"),
            ),
            const SizedBox(width: 4),
            Tooltip(
              message: (widget.installPath == null ||
                      widget.installPath!.isEmpty)
                  ? "未找到本地游戏目录，请先在「补丁注入」页扫描 Steam 库"
                  : "打开本机游戏目录",
              child: TextButton.icon(
                onPressed: (widget.installPath == null ||
                        widget.installPath!.isEmpty ||
                        _saving ||
                        _rescraping)
                    ? null
                    : _openTargetFolder,
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text("打开目标文件夹"),
              ),
            ),
          ],
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
              onPressed: _saving
                  ? null
                  : () => Navigator.pop(context, _savedAny ? true : null),
              child: const Text("关闭"),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _saving || _rescraping
                  ? null
                  : (_tabIndex == 0 ? _saveMetadata : _saveManifest),
              child: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(_tabIndex == 0 ? "保存元数据" : "保存配置"),
            ),
          ],
        ),
      ],
      child: SizedBox(
        width: 560,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.rulesOnly) PatchIdentityHeader(game: widget.match.gameName, appId: widget.match.appId, filename: widget.match.patchFilename ?? ''),
            if (!widget.rulesOnly) AppSegmentedTabs(
              selectedIndex: _tabIndex,
              tabs: const [
                AppSegmentedTab(0, Icons.edit_note_rounded, "元数据"),
                AppSegmentedTab(1, Icons.rule_folder_outlined, "补丁配置"),
              ],
              onChanged: (index) => setState(() => _tabIndex = index),
            ),
            const SizedBox(height: AppGap.md),
            if (_tabIndex == 0)
              _buildMetadataFields()
            else if (widget.rulesOnly)
              _PatchTreeDialog(key: _rulesKey, api: widget.api, match: widget.match, embedded: true, installPath: widget.installPath, manualEntry: true)
            else
              SizedBox(
                height: (MediaQuery.sizeOf(context).height * .46).clamp(160.0, 420.0).toDouble(),
                child: _PatchTreeDialog(
                  key: _rulesKey,
                  api: widget.api,
                  match: widget.match,
                   embedded: true,
                   installPath: widget.installPath,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildMetadataFields() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
            controller: _appIdCtrl,
            decoration: const InputDecoration(
                labelText: "Steam App ID",
                hintText: "Steam 商店游戏ID",
                isDense: true),
            keyboardType: TextInputType.number),
        const SizedBox(height: 10),
        TextField(
            controller: _labelCtrl,
            decoration: const InputDecoration(
                labelText: "别名 / 短名",
                hintText: "用于搜索与无 AppID 时的名称匹配",
                isDense: true)),
        const SizedBox(height: 10),
        TextField(
            controller: _gameNameCtrl,
            decoration: const InputDecoration(
                labelText: "游戏名称",
                hintText: "留空则回退到别名 / 文件名",
                isDense: true)),
        const SizedBox(height: 10),
        DropdownButtonFormField<String>(
            initialValue: _type,
            items: _SteamPatchScreenState._typeLabels.entries
                .map((e) => DropdownMenuItem(value: e.key, child: Text(e.value)))
                .toList(),
            onChanged: (v) => setState(() => _type = v ?? "misc"),
            decoration:
                const InputDecoration(labelText: "补丁类型", isDense: true)),
      ],
    );
  }
}
