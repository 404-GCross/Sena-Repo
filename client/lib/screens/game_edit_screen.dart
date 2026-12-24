/// Adaptive game metadata editor.
/// Desktop uses a two-column editor; mobile uses compact segmented sections.
library;

import "dart:convert";
import 'dart:async';
import 'dart:io' show File;
import 'game_edit/pending_image.dart';
import "dart:math" as math;
import "package:file_picker/file_picker.dart";

import "package:flutter/material.dart";
import "package:provider/provider.dart";
import "../services/logged_http.dart" as http;
import "package:path_provider/path_provider.dart";

import "../models/game.dart";
import '../models/log_models.dart';
import '../services/logger_service.dart';
import "../utils/description_markdown.dart";
import "../utils/source_icons.dart";
import "../utils/theme_utils.dart";
import "../providers/game_provider.dart";
import "../services/api_client.dart";
import "../services/scrape_service.dart";
import '../services/task_http_scope.dart';
import "../widgets/app_shell.dart";
import '../widgets/app_dialog.dart';
import '../widgets/dialog_text_input.dart';
import '../widgets/feedback_dialog.dart';
import "../widgets/game_description.dart";
import "../widgets/new_game_dialog.dart";
import "../widgets/read_scraper_sources.dart";
import "../widgets/nsfw_image.dart";
import "profile_edit_screen.dart";

part 'game_edit/target_dialog.dart';
part 'game_edit/mobile.dart';
part 'game_edit/desktop.dart';
part 'game_edit/editor_fields.dart';
part 'game_edit/metadata_search.dart';
part 'game_edit/metadata_apply.dart';
part 'game_edit/image_picker.dart';
part 'game_edit/metadata_import.dart';
part 'game_edit/media.dart';

class GameEditScreen extends StatefulWidget {
  final GameDetail game;
  const GameEditScreen({super.key, required this.game});

  @override
  State<GameEditScreen> createState() => _GameEditScreenState();
}

class _GameEditScreenState extends State<GameEditScreen> {
  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  late final TextEditingController _name,
      _dev,
      _alias,
      _desc,
      _date,
      _vndb,
      _steam,
      _bgm,
      _hikarinagi,
      _nextmoe,
      _notes,
      _bgUrl;
  bool _saving = false;
  bool _locked = false;
  bool _nameLocked = false;
  bool _isNsfw = false;
  bool _nsfwManual = false;
  bool _nsfwDirty = false;
  bool _nsfwPolicyDirty = false;
  int _lengthMinutes = 0;
  int _lengthCategory = 0;
  bool _tagsDirty = false;
  bool _readingScraperMode = false;
  bool _versionPasswordChanged = false;
  bool _desktopBgActionsHovered = false;
  String _tagSource = "metadata";
  String? _coverPath;
  final _pendingCover = PendingImage();
  final _pendingBackground = PendingImage();
  String? get _pendingCoverFilePath => _pendingCover.path;
  String? get _pendingBgFilePath => _pendingBackground.path;
  late List<GameVersion> _versions;
  late List<String> _tagNames;
  int _mobileSection = 0;
  int _coverVersion = 0;
  int _bgVersion = 0;

  String get _baseUrl => context.read<GameProvider>().api.baseUrl;
  Map<String, String> get _authHeaders =>
      context.read<GameProvider>().api.headers;

  Future<List<Map<String, dynamic>>> _searchMetadataSource(
    String source,
    String query,
  ) async {
    if (!_serverSideMetadataSources.contains(source)) {
      return ScrapeService.search(
        source,
        query,
        api: context.read<GameProvider>().api,
      );
    }

    return context.read<GameProvider>().api.searchMetadataCandidates(source: source, query: query);
  }

  @override
  void initState() {
    super.initState();
    final g = widget.game;
    _versions = List<GameVersion>.from(g.versions);
    _locked = g.metadataLocked;
    _nameLocked = g.nameLocked;
    _tagNames = _normalizeTagNames(g.tags.map((tag) => tag.name));
    _coverPath = g.coverPath;
    _isNsfw = g.isNsfw;
    _nsfwManual = g.nsfwManual;
    _lengthMinutes = g.lengthMinutes;
    _lengthCategory = g.length;
    _coverVersion = DateTime.now().millisecondsSinceEpoch;
    _name = TextEditingController(text: g.name);
    _dev = TextEditingController(text: g.developer ?? "");
    _alias = TextEditingController(text: g.alias ?? "");
    _desc = TextEditingController(text: g.description ?? "");
    _date = TextEditingController(text: g.releaseDate ?? "");
    _vndb = TextEditingController(text: g.vndbId ?? "");
    _steam = TextEditingController(text: g.steamId ?? "");
    _bgm = TextEditingController(text: g.bangumiId ?? "");
    _hikarinagi = TextEditingController(text: g.hikarinagiId ?? "");
    _nextmoe = TextEditingController(text: g.nextmoeId ?? "");
    _bgUrl = TextEditingController(text: g.bgPath ?? "");
    _notes = TextEditingController();
    for (final controller in [
      _dev,
      _alias,
      _desc,
      _date,
      _vndb,
      _steam,
      _bgm,
      _hikarinagi,
      _nextmoe,
      _bgUrl
    ]) {
      controller.addListener(_onMetadataEdited);
    }
  }

  void _onMetadataEdited() {
    if (mounted) setState(() {});
  }

  List<String> _parseTagInput(String raw) {
    return _normalizeTagNames(raw.split(RegExp(r"[,，;；\n\r]+")));
  }

  void _setManualTags(Iterable<String> names) {
    final normalized = _normalizeTagNames(names);
    setState(() {
      _tagNames = normalized;
      _tagsDirty = true;
      _tagSource = "user";
    });
  }

  Future<void> _showAddTagDialog() async {
    final value = await showDialogTextInput(context, title: '新增标签', section: '游戏编辑　/　标签', label: '标签名称',
      hint: '例如：视觉小说，已通关', help: '可用逗号或换行一次添加多个标签。', action: '添加标签', maxLines: 4);
    if (value == null || !mounted) return;
    final tags = _parseTagInput(value);
    if (tags.isNotEmpty) _setManualTags([..._tagNames, ...tags]);
  }

  Future<void> _showEditTagDialog(int index) async {
    if (index < 0 || index >= _tagNames.length) return;
    final value = await showDialogTextInput(context, title: '编辑标签', section: '游戏编辑　/　标签', label: '标签名称',
      initial: _tagNames[index], allowEmpty: true, hint: '例如：已通关', help: '留空并保存会删除这个标签。');
    if (value == null || !mounted) return;
    final next = List<String>.from(_tagNames);
    final name = value.trim();
    if (name.isEmpty) {
      next.removeAt(index);
    } else {
      next[index] = name;
    }
    _setManualTags(next);
  }

  void _removeTagAt(int index) {
    if (index < 0 || index >= _tagNames.length) return;
    final next = List<String>.from(_tagNames)..removeAt(index);
    _setManualTags(next);
  }

  void _clearTags() {
    if (_tagNames.isEmpty) return;
    _setManualTags(const <String>[]);
  }

  Future<void> _save({bool popOnSave = true}) async {
    setState(() => _saving = true);
    final logger = LoggerService();
    final origin = logger.effectiveContext;
    final fields = {'game_id': widget.game.id, 'tags_changed': _tagsDirty};
    var stage = '保存游戏资料';
    _showLoadingDialog();
    try {
      final g = widget.game;
      if (_pendingCoverFilePath != null) {
        stage = '上传封面';
        await _uploadLocalImage(_pendingCoverFilePath!, cover: true);
        if (!mounted) return;
      }
      if (_pendingBgFilePath != null) {
        stage = '上传背景';
        await _uploadLocalImage(_pendingBgFilePath!, cover: false);
        if (!mounted) return;
      }
      final body = {
        "name": _name.text.trim(),
        "developer": _dev.text.trim(),
        "alias": _alias.text.trim(),
        "description": _desc.text.trim(),
        "release_date": _date.text.trim(),
        "bg_path": _bgUrl.text.trim(),
        "vndb_id": _vndb.text.trim(),
        "steam_id": _steam.text.trim(),
        "bangumi_id": _bgm.text.trim(),
        "hikarinagi_id": _hikarinagi.text.trim(),
        "nextmoe_id": _nextmoe.text.trim(),
        if (_nsfwDirty) "is_nsfw": _isNsfw,
        if (_nsfwPolicyDirty) "nsfw_manual": _nsfwManual,
        "length": _lengthCategory,
        "length_minutes": _lengthMinutes,
      };
      if (_tagsDirty) {
        body["tag_names"] = _tagNames;
        body["tag_source"] = _tagSource;
      }
      stage = '保存游戏资料';
      final resp = await http.put(
        Uri.parse("$_baseUrl/api/games/${g.id}"),
        headers: {"Content-Type": "application/json", ..._authHeaders},
        body: jsonEncode(body),
      );
      if (resp.statusCode != 200) {
        logger.record(LogLevel.warning, 'game.save', '$stage 未完成（HTTP ${resp.statusCode}）',
            module: 'library', fields: fields, origin: origin, visibility: LogVisibility.management);
        if (mounted) Navigator.pop(context);
        if (mounted) setState(() => _saving = false);
        await _showError("保存失败 (${resp.statusCode}): ${resp.body}");
        return;
      }
      logger.record(LogLevel.info, 'game.save', '游戏资料已保存',
          module: 'library', fields: fields, origin: origin, visibility: LogVisibility.management);
      _nsfwDirty = false;
      _nsfwPolicyDirty = false;
      if (mounted) Navigator.pop(context); // close loading dialog
      if (popOnSave && mounted) Navigator.pop(context, true);
    } catch (e) {
      logger.record(LogLevel.error, 'game.save', '$stage 失败（${e.runtimeType}）',
          module: 'library', fields: fields, origin: origin, visibility: LogVisibility.management);
      if (mounted) Navigator.pop(context); // close loading dialog
      await _showError("$e");
    }
    if (mounted) {
      setState(() {
        _saving = false;
        _coverVersion = DateTime.now().millisecondsSinceEpoch;
      });
    }
  }

  void _showLoadingDialog() {
    showAppDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: Center(
          child: Card(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(strokeWidth: 3),
                  SizedBox(width: 16),
                  Text("保存中...", style: TextStyle(fontSize: 15)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _moveVersionDialog(GameVersion version) => _transferGame(version);

  Future<void> _mergeGameDialog() => _transferGame(null);

  Future<void> _transferGame(GameVersion? version) async {
    final api = context.read<GameProvider>().api;
    final scope = api.sessionScope;
    final id = await showAppDialog<int>(context: context,
        builder: (_) => _GameTargetDialog(api, widget.game, version));
    if (!mounted || id == null || id <= 0 || scope != api.sessionScope) return;
    _showLoadingDialog();
    try {
      try {
        await api.transferGame(widget.game.id, id, versionId: version?.id);
      } finally {
        if (mounted) Navigator.pop(context);
      }
      if (mounted && scope == api.sessionScope) Navigator.pop(context, true);
    } catch (error) {
      await _showError('$error');
    }
  }

  Future<void> _changeVersionPlatform(GameVersion version) async {
    final options = context
        .read<GameProvider>()
        .platforms
        .map((category) => {"label": category.name, "value": category.name})
        .toList();
    final selected = await showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("修改平台"),
        content: SingleChildScrollView(
          child: RadioGroup<String>(
            groupValue: version.platform,
            onChanged: (v) => Navigator.pop(ctx, v ?? version.platform),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [for (final item in options) RadioListTile<String>(
                value: item['value']!,
                toggleable: true,
                title: Text(item["label"]!),
              )],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
        ],
      ),
    );
    if (selected == null || !mounted) return;
    await _updateVersion(version, {"platform": selected});
  }

  Future<void> _changeVersionPassword(GameVersion version) async {
    final ctrl = TextEditingController(text: version.extractPassword ?? "");
    final password = await showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("预填解压密码"),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: "解压密码",
            helperText: "留空保存可清除预填密码",
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text("保存"),
          ),
        ],
      ),
    );
    if (password == null) return;
    final updated = await _updateVersion(version, {"extract_password": password});
    if (updated && mounted) {
      setState(() => _versionPasswordChanged = true);
    }
  }

  Future<bool> _updateVersion(
    GameVersion version,
    Map<String, dynamic> body,
  ) async {
    try {
      final resp = await http.put(
        Uri.parse(
          "$_baseUrl/api/games/${widget.game.id}/versions/${version.id}",
        ),
        headers: {"Content-Type": "application/json", ..._authHeaders},
        body: jsonEncode(body),
      );
      if (resp.statusCode != 200) {
        await _showError("版本更新失败 (${resp.statusCode}): ${resp.body}");
        return false;
      }
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final updated = GameVersion.fromJson(
        data["version"] as Map<String, dynamic>,
      );
      if (!mounted) return false;
      setState(() {
        final index = _versions.indexWhere((v) => v.id == updated.id);
        if (index >= 0) _versions[index] = updated;
      });
      return true;
    } catch (e) {
      await _showError("版本更新失败: $e");
      return false;
    }
  }

  Future<void> _showMsg(String m) async { if (mounted) await showFeedbackDialog(context, m); }
  Future<void> _showError(String m) async { if (mounted) await showFeedbackDialog(context, m, error: true); }

  Future<void> _toggleLock() async {
    final target = !_locked;
    if (target) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text("锁定元数据"),
          content: const Text(
            "锁定后该条目的元数据、封面、标签与版本信息将不可修改，需要解锁后才能编辑。",
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text("取消"),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text("锁定"),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    try {
      final locked = await context
          .read<GameProvider>()
          .api
          .setGameMetadataLock(widget.game.id, target);
      if (!mounted) return;
      setState(() => _locked = locked);
    } catch (e) {
      await _showError("${target ? "锁定" : "解锁"}失败: $e");
    }
  }

  Future<void> _toggleNameLock() async {
    final target = !_nameLocked;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(target ? "锁定名称" : "恢复自动命名"),
        content: Text(
          target
              ? "锁定后，扫描不会再用目录名覆盖当前名称和会社；手动编辑仍然可用。"
              : "解锁后，下次扫描可能用目录名覆盖当前名称和会社。",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text("取消"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(target ? "锁定" : "解锁"),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final locked = await context
          .read<GameProvider>()
          .api
          .setGameNameLock(widget.game.id, target);
      if (!mounted) return;
      setState(() => _nameLocked = locked);
    } catch (e) {
      await _showError("${target ? "锁定" : "解锁"}名称失败: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.game;
    final hasCover = _coverPath != null && _coverPath!.isNotEmpty;
    final mediaWidth = MediaQuery.sizeOf(context).width;
    final isDesktop = mediaWidth >= 980;

    return AppScaffold(
      title: "编辑游戏",
      subtitle: g.name,
      leading: const Icon(Icons.edit_note_outlined, size: 24),
      onBack: () => Navigator.pop(context, _versionPasswordChanged),
      scrollable: false,
      padding: EdgeInsets.zero,
      maxWidth: 1280,
      actions: [
        AppActionButton(
          icon: Icons.cloud_download_outlined,
          label: _readingScraperMode ? "正在读取…" : "下载元数据",
          busy: _readingScraperMode,
          onPressed: _locked ? null : _downloadMetadata,
        ),
        if (isDesktop)
          AppActionButton(
            icon: Icons.merge_outlined,
            label: "合并游戏",
            onPressed: _locked ? null : _mergeGameDialog,
          ),
        if (isDesktop)
          AppActionButton(
            icon: Icons.delete_outline,
            label: "删除",
            color: Colors.red,
            onPressed: _locked ? null : _confirmDelete,
          ),
        AppActionButton(
          icon: _locked ? Icons.lock_rounded : Icons.lock_open_rounded,
          label: _locked ? "解锁" : "锁定",
          color: _locked ? Colors.amber[700] : null,
          filled: _locked,
          onPressed: _toggleLock,
        ),
        if (g.entrySource == "library")
          AppActionButton(
            icon: _nameLocked
                ? Icons.lock_rounded
                : Icons.drive_file_rename_outline,
            label: _nameLocked ? "名称已锁" : "锁定名称",
            color: _nameLocked ? Colors.blue : null,
            filled: _nameLocked,
            onPressed: _toggleNameLock,
          ),
        if (isDesktop)
          AppActionButton(
            icon: Icons.save_outlined,
            label: "保存",
            filled: true,
            busy: _saving,
            onPressed: (_saving || _locked) ? null : _save,
          ),
      ],
      child: isDesktop
          ? _desktopEditor(g, hasCover: hasCover)
          : _mobileEditor(g, hasCover: hasCover),
    );
  }

  Future<void> _confirmDelete() async {
    final confirmed = await confirmDestructiveAction(context, section: '游戏编辑', title: '删除游戏？', item: widget.game.name,
      message: '此条目将从游戏库移除，不会删除本地文件。', action: '删除游戏');
    if (confirmed != true || !mounted) return;
    await context.read<GameProvider>().deleteGame(widget.game.id);
    if (mounted) Navigator.pop(context, true);
  }

  @override
  void dispose() {
    unawaited(_pendingCover.clear());
    unawaited(_pendingBackground.clear());
    for (final controller in [
      _dev,
      _alias,
      _desc,
      _date,
      _vndb,
      _steam,
      _bgm,
      _hikarinagi,
      _nextmoe,
      _bgUrl
    ]) {
      controller.removeListener(_onMetadataEdited);
    }
    _name.dispose();
    _dev.dispose();
    _alias.dispose();
    _desc.dispose();
    _date.dispose();
    _vndb.dispose();
    _steam.dispose();
    _bgm.dispose();
    _hikarinagi.dispose();
    _nextmoe.dispose();
    _bgUrl.dispose();
    _notes.dispose();
    super.dispose();
  }
}
