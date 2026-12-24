/// Steam patch injection screen — PC-only (Windows / Linux).
library;

import "dart:async";
import "agent_screen.dart";
import "dart:io" show Directory, Platform;

import "package:flutter/material.dart";
import "package:provider/provider.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:font_awesome_flutter/font_awesome_flutter.dart";

import "../providers/game_provider.dart";
import "../utils/local_dirs.dart";
import "../utils/theme_utils.dart";
import "../services/file_open_service.dart";
import "../services/steam_service.dart";
import '../services/agent_service.dart';
import '../services/archive_safety.dart';
import '../widgets/steam_patch_layout.dart';
import '../widgets/steam_library_path.dart';
import '../widgets/patch_configuration_dialog.dart';
import '../widgets/patch_progress_bar.dart';
import '../models/patch_progress.dart';
import '../widgets/patch_task_progress.dart';
import '../widgets/agent_scan_progress.dart';
import '../widgets/app_dialog.dart';
import "../widgets/app_shell.dart";
import "../widgets/feedback_dialog.dart";

part 'steam_patch/edit.dart';
part 'steam_patch/manifest.dart';
part 'steam_patch/target_directory.dart';
part 'steam_patch/keywords.dart';
part 'steam_patch/server_library.dart';
part 'steam_patch/client_library.dart';

class SteamPatchScreen extends StatefulWidget {
  const SteamPatchScreen({super.key});
  @override
  State<SteamPatchScreen> createState() => _SteamPatchScreenState();
}

class _SteamPatchScreenState extends State<SteamPatchScreen> {
  void _update(VoidCallback change) {
    if (mounted) setState(change);
  }

  int _tabIndex = 0; // 0=客户端, 1=服务端
  bool _isAdmin = false;
  String _clientQuery = "";
  String _serverQuery = "";
  final Set<String> _expandedKeys = {};
  final ScrollController _serverListCtrl = ScrollController();
  final Map<String, GlobalKey> _serverCardKeys = {};
  String? _highlightKey;
  Timer? _highlightTimer;
  final TextEditingController _clientSearchCtrl = TextEditingController();
  final TextEditingController _serverSearchCtrl = TextEditingController();

  // Client tab
  String? _commonDir;
  List<PatchMatch> _matches = [];
  bool _loading = false;
  String? _status;
  bool _showNoPatch = false;
  final Map<String, PatchProgress> _injectState = {};
  final Map<String, PatchProgress> _configuring = {};

  // Server tab
  List<Map<String, dynamic>> _serverPatches = [];
  bool _serverLoading = false;
  bool _serverLoaded = false;
  bool _rescraping = false;
  String? _serverStatus;
  Future<void>? _serverLoadFuture;
  // Optimistic lock state so the button flips immediately; cleared once the
  // server list is reloaded (or reverted when the request fails).
  final Map<String, bool> _lockedOverrides = {};

  @override
  void initState() {
    super.initState();
    _loadSavedDir();
    _loadIsAdmin();
    unawaited(_loadServerPatches());
  }

  Future<void> _loadIsAdmin() async {
    final prefs = await SharedPreferences.getInstance();
    final isAdmin = prefs.getBool("is_admin") ?? false;
    if (mounted) setState(() => _isAdmin = isAdmin);
  }

  @override
  void dispose() {
    _clientSearchCtrl.dispose();
    _serverSearchCtrl.dispose();
    _serverListCtrl.dispose();
    _highlightTimer?.cancel();
    super.dispose();
  }

  bool _clientMatchHit(PatchMatch m, String query) {
    return m.gameName.toLowerCase().contains(query) ||
        m.installDir.toLowerCase().contains(query) ||
        m.appId.toLowerCase().contains(query) ||
        (m.label ?? "").toLowerCase().contains(query) ||
        (m.patchFilename ?? "").toLowerCase().contains(query);
  }

  bool _serverPatchHit(Map<String, dynamic> p, String query) {
    return [p["display_name"], p["label"], p["display_file"], p["file"], p["app_id"]]
        .whereType<Object>()
        .any((value) => value.toString().toLowerCase().contains(query));
  }

  Future<void> _jumpToServerPatch(PatchMatch m) async {
    final immediateKey = (m.patchLookupKey ?? "").trim();
    setState(() {
      _tabIndex = 1;
      _serverQuery = "";
      _serverSearchCtrl.clear();
      if (immediateKey.isNotEmpty) {
        _expandedKeys.add(immediateKey);
        _highlightKey = immediateKey;
      }
    });
    _startHighlightTimer();

    if (!_serverLoaded) {
      final loading = _serverLoadFuture;
      if (loading != null) {
        await loading;
      } else {
        await _loadServerPatches();
      }
      if (!mounted) return;
    }

    var key = immediateKey.isNotEmpty && _hasServerPatchKey(immediateKey)
        ? immediateKey
        : _findServerPatchKey(m);
    if (key.isEmpty) {
      // The local index may be stale: reload once before giving up.
      await _loadServerPatches();
      if (!mounted) return;
      key = _findServerPatchKey(m);
    }
    if (key.isEmpty) {
      setState(() => _highlightKey = null);
      _highlightTimer?.cancel();
      _showMsg("补丁配置里没有找到对应条目");
      return;
    }
    setState(() {
      _expandedKeys.add(key);
      _highlightKey = key;
    });
    _startHighlightTimer();
    _scrollToServerCard(key);
  }

  bool _hasServerPatchKey(String key) {
    for (final p in _serverPatches) {
      if ((p["lookup_key"] ?? p["patch_id"] ?? "").toString() == key) {
        return true;
      }
    }
    return false;
  }

  void _startHighlightTimer() {
    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _highlightKey = null);
    });
  }

  void _scrollToServerCard(String key) {
    var attempts = 0;
    void tryScroll() {
      if (!mounted) return;
      final ctx = _serverCardKeys[key]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(ctx,
            duration: const Duration(milliseconds: 300), alignment: 0.15);
        return;
      }
      if (attempts++ < 5) {
        Future.delayed(const Duration(milliseconds: 200), tryScroll);
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => tryScroll());
  }

  String _findServerPatchKey(PatchMatch m) {
    final lookupKey = (m.patchLookupKey ?? "").trim();
    final appId = m.appId.trim();
    final fileName = (m.patchFilename ?? "").split("/").last.trim();
    if (lookupKey.isNotEmpty) {
      for (final p in _serverPatches) {
        final key = (p["lookup_key"] ?? p["patch_id"] ?? "").toString();
        if (key == lookupKey) return key;
      }
    }
    if (fileName.isNotEmpty) {
      for (final p in _serverPatches) {
        final file =
            (p["display_file"] ?? p["file"] ?? "").toString().split("/").last;
        if (file == fileName) {
          return (p["lookup_key"] ?? p["patch_id"] ?? "").toString();
        }
      }
    }
    if (appId.isNotEmpty) {
      for (final p in _serverPatches) {
        if ((p["app_id"] ?? "").toString() == appId) {
          return (p["lookup_key"] ?? p["patch_id"] ?? "").toString();
        }
      }
    }
    return "";
  }

  Widget _buildSearchField({
    required TextEditingController controller,
    required String hint,
    required ValueChanged<String> onChanged,
  }) {
    return SizedBox(
      height: 36,
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        style: AppText.bodySmall,
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: AppText.bodySmall.copyWith(color: hintColor(context)),
          prefixIcon: const Icon(Icons.search_rounded, size: 18),
          prefixIconConstraints:
              const BoxConstraints(minWidth: 32, minHeight: 32),
          suffixIcon: controller.text.isNotEmpty
              ? IconButton(
                  icon: const Icon(Icons.clear_rounded, size: 16),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    controller.clear();
                    onChanged("");
                  },
                )
              : null,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: 8),
          filled: true,
          fillColor: cardBg(context).withValues(alpha: 0.6),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: cardBorder(context)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: cardBorder(context)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: Theme.of(context).colorScheme.primary),
          ),
        ),
      ),
    );
  }

  Future<void> _loadSavedDir() async {
    final prefs = await SharedPreferences.getInstance();
    final saved =
        prefs.getString("steamapps_dir") ?? prefs.getString("steam_common_dir");
    if (saved != null && saved.isNotEmpty && mounted) {
      setState(() {
        _commonDir = saved;
        _status = "已加载上次选择的 Steam 库，正在自动扫描...";
      });
      unawaited(_scanAndCheck());
    }
  }

  Future<void> _pickDirectory() async {
    final dir = await SteamService.pickSteamDir();
    if (dir != null && mounted) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString("steamapps_dir", dir);
      setState(() {
        _commonDir = dir;
        _matches = [];
        _status = null;
      });
      _scanAndCheck();
    }
  }

  Future<void> _scanAndCheck() async {
    if (_commonDir == null) {
      final dir = await LocalDirs.ensureSteamappsDir(context);
      if (dir == null || !mounted) return;
      setState(() {
        _commonDir = dir;
        _matches = [];
        _status = null;
      });
    }
    setState(() {
      _loading = true;
      _status = "正在扫描本地 Steam 库...";
    });
    final games = SteamService.scanInstalledGames(_commonDir!);
    if (!mounted) return;
    try {
      final api = context.read<GameProvider>().api;
      setState(() => _status = "正在匹配补丁 (${games.length} 个游戏)...");
      final matches = await SteamService.checkPatches(api, games);
      if (!mounted) return;
      // Server returns Chinese game_name from patches.json for patched games
      matches.sort((a, b) {
        if (a.patchAvailable != b.patchAvailable) {
          return a.patchAvailable ? -1 : 1;
        }
        if (a.manifestReady != b.manifestReady) {
          return a.manifestReady ? -1 : 1;
        }
        return a.gameName.compareTo(b.gameName);
      });
      final available = matches.where((m) => m.patchAvailable).length;
      final ready = matches.where((m) => m.patchAvailable && m.manifestReady).length;
      setState(() {
        _matches = matches;
        _loading = false;
        _status = available > 0
            ? "扫描完成 — ${matches.length} 个游戏，$available 个匹配补丁，$ready 个可直接注入"
            : "扫描完成 — ${matches.length} 个游戏，暂无可用补丁";
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _status = "补丁检测失败: $e";
        _matches = games
            .map((g) => PatchMatch(
                appId: g.appId,
                gameName: g.name,
                installDir: g.installDir,
                patchAvailable: false))
            .toList();
      });
    }
  }

  List<PatchMatch> get _availablePatches =>
      _matches.where((m) => m.patchAvailable).toList();
  List<PatchMatch> get _readyPatches =>
      _matches.where((m) => m.patchAvailable && m.manifestReady).toList();
  List<PatchMatch> get _noPatchGames =>
      _matches.where((m) => !m.patchAvailable).toList();

  // ── Server tab ──

  Future<void> _loadServerPatches() {
    final future = _doLoadServerPatches();
    _serverLoadFuture = future;
    return future;
  }

  Future<void> _doLoadServerPatches() async {
    setState(() {
      _serverLoading = true;
      _serverStatus = null;
    });
    try {
      final api = context.read<GameProvider>().api;
      final data = await SteamService.listPatches(api);
      final patches =
          (data["patches"] as List?)?.cast<Map<String, dynamic>>() ?? [];
      final needsScan = data["needs_scan"] == true;
      if (!mounted) return;
      setState(() {
        _serverPatches = patches;
        _serverLoading = false;
        _serverLoaded = true;
        if (patches.isEmpty && needsScan) {
          _serverStatus = "未建立补丁索引，点击“扫描补丁”生成";
        } else if (needsScan) {
          _serverStatus = "共 ${patches.length} 个补丁索引，建议手动扫描刷新大小信息";
        } else {
          _serverStatus = "共 ${patches.length} 个补丁索引";
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _serverLoading = false;
        _serverLoaded = false;
        _serverStatus = "加载失败: $e";
      });
    }
  }

  Future<void> _pickScanMode() async {
    final api = context.read<GameProvider>().api;
    try {
      final method = await chooseScanMode(context, api, 'patch');
      if (method == null || !mounted) return;
      if (method == 'agent') {
        await startAgentTask(context, api, 'patch');
        if (mounted) await _loadServerPatches();
        return;
      }
    } catch (e) {
      if (mounted) _showMsg('智能体扫描启动失败: $e');
      return;
    }
    var selected = "merge";
    final mode = await showAppDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AppDialog(
          section: 'Steam 补丁　/　扫描任务', title: '扫描补丁',
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, selected),
                style: selected == 'reset' ? FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error, foregroundColor: Theme.of(ctx).colorScheme.onError) : null,
                child: Text(selected == 'reset' ? '清空并重扫' : '开始扫描')),
          ],
          child: RadioGroup<String>(groupValue: selected, onChanged: (v) => setDialogState(() => selected = v ?? selected), child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DialogRadioCard(value: 'merge', selected: selected == 'merge', title: '合并刷新', description: '保留规则、名称与锁定，新增文件入库，移除已丢失的条目。'),
              DialogRadioCard(value: 'metadata', selected: selected == 'metadata', title: '仅清空元数据', description: '保留规则、状态与锁定，重新解析 AppID、名称、标签和类型。'),
              DialogRadioCard(value: 'reset', selected: selected == 'reset', danger: true, title: '清空重扫', description: '丢弃全部已配置信息，按磁盘文件重建补丁索引。'),
            ],
          )),
        ),
      ),
    );
    if (mode == null || !mounted) return;
    await _scanServerPatches(mode);
  }

  Future<void> _scanServerPatches(String mode, {EmptyPatchRoot? confirmed}) async {
    final api = context.read<GameProvider>().api;
    final scope = api.sessionScope;
    setState(() {
      _serverLoading = true;
      _serverStatus = switch (mode) {
        "reset" => "正在清空重扫...",
        "metadata" => "正在清空元数据...",
        _ => "正在扫描...",
      };
    });
    try {
      final result = await SteamService.scanPatches(api, mode: mode, confirmed: confirmed);
      if (!mounted || scope != api.sessionScope) return;
      final scanned = (result["scanned"] as int?) ?? 0;
      setState(() {
        _serverLoading = false;
      });
      await _loadServerPatches();
      if (!mounted) return;
      if (confirmed != null) {
        await _showMsg(result['message']?.toString() ?? '已清理指定空目录的补丁索引');
        return;
      }
      if(result['status']=='cancelled') {setState(()=>_serverStatus='扫描已停止，原补丁索引已保留');return;}
      if (_commonDir != null && _commonDir!.isNotEmpty) {
        setState(() => _tabIndex = 0);
        _scanAndCheck();
        _showMsg("扫描完成，找到 $scanned 个文件。正在匹配本地 Steam 库...");
      } else {
        _showMsg("扫描完成，找到 $scanned 个补丁文件");
      }
    } on EmptyPatchRoot catch (e) {
      if (!mounted || scope != api.sessionScope) return;
      setState(() { _serverLoading = false; _serverStatus = e.message; });
      final ok = await confirmDestructiveAction(context, section: 'Steam 补丁　/　扫描',
        title: '补丁目录 #${e.rootId} 确实已搬空？', message: '${e.message}。如果只是掉盘，请取消并恢复挂载。确认后会重新检查，只移除这个空目录的索引记录和安装规则。', action: '确认已搬空');
      if (ok == true && mounted && scope == api.sessionScope) await _scanServerPatches('merge', confirmed: e);
    } catch (e) {
      if (!mounted || scope != api.sessionScope) return;
      setState(() {
        _serverLoading = false;
        _serverStatus = "扫描失败: $e";
      });
      await _showMsg('扫描失败：$e', error: true);
    } finally {
      if (mounted && scope != api.sessionScope) setState(() => _serverLoading = false);
    }
  }

  Future<void> _rescrapeAll() async {
    final api = context.read<GameProvider>().api;
    setState(() {
      _rescraping = true;
      _serverStatus = "正在批量刮削 AppID ...";
    });
    try {
      final result = await SteamService.rescrapeAllPatches(api);
      if (!mounted) return;
      if (result['status']=='cancelled') {
        setState((){_rescraping=false;_serverStatus='刮削已停止，原补丁索引已保留';});
        return;
      }
      final updated = result["updated"] ?? 0;
      final total = result["total"] ?? 0;
      final lockedCount = (result["locked"] as num?)?.toInt() ?? 0;
      _showMsg("批量刮削完成: $updated / $total 个更新${lockedCount > 0 ? "\n跳过已锁定 $lockedCount 条" : ""}");
      _loadServerPatches();
    } catch (e) {
      if (mounted) _showMsg("批量刮削失败: $e", error: true);
    }
    if (mounted) {
      setState(() {
        _rescraping = false;
        _serverStatus = null;
      });
    }
  }

  Future<void> _showMsg(String msg, {bool error = false}) async {
    if (mounted) await showFeedbackDialog(context, msg, error: error);
  }

  // ── Inject ──

  String _gameInstallPath(PatchMatch m) {
    if (_commonDir != null && _commonDir!.isNotEmpty) {
      return "${_commonDir!}${Platform.pathSeparator}common${Platform.pathSeparator}${m.installDir}";
    }
    return m.installDir;
  }

  Future<void> _openGameDir(PatchMatch m) async {
    final path = _gameInstallPath(m);
    try {
      final opened = await FileOpenService.openTargetFolder(path);
      if (!opened) {
        _showMsg("无法打开游戏目录\n$path", error: true);
      }
    } catch (e) {
      if (mounted) _showMsg("无法打开游戏目录: $e", error: true);
    }
  }

  Future<String> _checkedGamePath(PatchMatch m) async {
    final lib = _commonDir;
    if (lib == null || m.installDir.isEmpty) throw StateError('未找到本地游戏');
    final common = await SafeFileTree.open('$lib${Platform.pathSeparator}common');
    final path = await common.checkedPath(m.installDir);
    final tree = await SafeFileTree.open(path);
    await Directory(tree.root).list(followLinks: false).isEmpty;
    return tree.root;
  }

  Future<void> _configurePatch(PatchMatch m) async {
    if (!_isAdmin || _configuring.containsKey(m.appId)) return;
    final agent = AgentService(context.read<GameProvider>().api);
    Future<String?> check() async {
      try { await _checkedGamePath(m); } catch (_) { return '本地游戏目录不存在或不可读，请检查 Steam 库。'; }
      try {
        final settings = await agent.settings();
        if (settings['enabled'] != true || '${settings['model'] ?? ''}'.trim().isEmpty) return '请先在智能体设置中启用并选择模型。';
      } catch (_) { return '无法读取智能体设置，仍可手动配置。'; }
      return null;
    }
    final availability = check();
    final mode = await showAppDialog<PatchConfigurationMode>(context: context, builder: (_) =>
      PatchConfigurationDialog(game: m.gameName, appId: m.appId, filename: m.patchFilename ?? '', unavailableReason: availability, remote: m.sourceType == 'openlist'));
    if (!mounted || mode == null) return;
    if (mode == PatchConfigurationMode.manual) { await _showEditDialog(m, rulesOnly: true); return; }
    if (_configuring.containsKey(m.appId) || _injectState.containsKey(m.appId)) return;
    setState(() => _configuring[m.appId] = const PatchProgress(PatchStage.readingGame));
    try {
      final result = await SteamService.configureLocalPatch(agent, m, _checkedGamePath(m), (progress) {
        if (mounted) setState(() => _configuring[m.appId] = progress);
      });
      if (!mounted) return;
      setState(() => _configuring.remove(m.appId));
      if (result['status'] == 'confirmed') {
        await showFeedbackDialog(context, '${m.gameName}\n${result['patch_dir'] == '' ? '补丁根目录' : result['patch_dir']} → ${result['target_dir'] == '' ? '游戏根目录' : result['target_dir']}', title: '补丁规则已保存', icon: Icons.check_circle_outline);
        if (mounted) { await _loadServerPatches(); if (mounted) await _scanAndCheck(); }
      } else {
        final edit = await showAppDialog<bool>(context: context, builder: (ctx) => AppDialog(section: 'Steam 补丁　/　智能配置',
          title: '需要手动确认',
          actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('关闭')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('转手动配置'))], child: Text(result['message']?.toString() ?? '未能确定唯一的复制规则。')));
        if (mounted && edit == true) await _showEditDialog(m, rulesOnly: true);
      }
    } catch (e) {
      if (mounted) {
        final stage = _configuring[m.appId]?.stage.label;
        setState(() => _configuring.remove(m.appId));
        await showFeedbackDialog(context, stage == null ? '补丁配置未完成' : '未完成：$stage', title: '智能配置未完成', error: true, details: '$e');
      }
    }
  }

  Future<void> _startInjection(PatchMatch m) async {
    if (!m.manifestReady || _configuring.containsKey(m.appId)) return;
    final steamapps = await LocalDirs.ensureSteamappsDir(context);
    if (steamapps == null || !mounted) return;
    final existing = _injectState[m.appId];
    if (_configuring.containsKey(m.appId) || (existing != null && existing.stage != PatchStage.paused)) return;
    final api = context.read<GameProvider>().api;
    final lookupKey = SteamService.patchLookupKey(
      appId: m.appId,
      file: m.patchFilename,
      lookupKey: m.patchLookupKey,
    );
    setState(() => _injectState[m.appId] = const PatchProgress(PatchStage.requestingLink));
    try {
      final fullPath = await _checkedGamePath(m);
      // Signed URL first: it carries no token, so aria2 can fetch the patch too.
      final link = await SteamService.patchDownloadLink(api, lookupKey);
      final result = await SteamService.injectPatch(
        appId: m.appId,
        downloadUrl: link.url,
        expiresAt: link.expiresAt,
        expectedSha256: link.sha256,
        serverBaseUrl: api.baseUrl,
        patchLookupKey: lookupKey,
        sourceType: m.sourceType ?? "local",
        installDir: fullPath,
        patchFilename: m.patchFilename ?? "patch_${m.appId}.zip",
        patchDir: m.patchDir,
        targetDir: m.targetDir,
        onProgress: (progress) {
          if (mounted && _injectState[m.appId]?.stage != PatchStage.cancelling) {
            setState(() => _injectState[m.appId] = progress);
          }
        },
      );
      if (!mounted) return;
      if (result["error"] != null) {
        final err = result["error"] as String;
        if (err == "已暂停") {
          setState(() => _injectState[m.appId] = const PatchProgress(PatchStage.paused));
          return;
        }
        if (err == "已取消") {
          setState(() => _injectState.remove(m.appId));
          return;
        }
        setState(() => _injectState[m.appId] = PatchProgress(PatchStage.failed, error: err));
        await _showMsg("注入失败\n${result["error"]}", error: true);
      } else {
        setState(() => _injectState.remove(m.appId));
        await _showMsg("注入完成\n${result["output"] ?? fullPath}");
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          if (existing != null) {
            _injectState[m.appId] = existing;
          } else {
            _injectState.remove(m.appId);
          }
        });
        await showFeedbackDialog(context, '$e', title: '注入失败', error: true);
      }
    }
  }

  void _cancelInjection(String appId) {
    SteamService.cancelInjection(appId);
    setState(() {
      if (_injectState[appId]?.stage == PatchStage.paused) {
        _injectState.remove(appId);
      } else {
        _injectState[appId] = const PatchProgress(PatchStage.cancelling);
      }
    });
  }

  void _pauseInjection(String appId) {
    SteamService.pauseInjection(appId);
    // State will update via onProgress callback → "paused" detected in _startInjection
  }

  // ── Build ──

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AppBackdrop(
        child: Column(children: [
          AppPageHeader(
            leading: FaIcon(
              FontAwesomeIcons.steam,
              size: 24,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: "Steam 补丁注入",
            subtitle: "客户端负责浏览与注入，服务端负责补丁匹配与规则配置",
            actions: [
              AppSegmentedTabs(
                selectedIndex: _tabIndex,
                tabs: const [
                  AppSegmentedTab(0, Icons.computer, "补丁注入"),
                  AppSegmentedTab(1, Icons.dns_outlined, "补丁配置"),
                ],
                onChanged: (index) {
                  setState(() => _tabIndex = index);
                  if (index == 1 && !_serverLoaded && !_serverLoading) {
                    _loadServerPatches();
                  } else if (index == 0 &&
                      _commonDir != null &&
                      !_loading &&
                      _injectState.isEmpty && _configuring.isEmpty) {
                    unawaited(_scanAndCheck());
                  }
                },
              ),
              if (_isAdmin)
                AppActionButton(
                  icon: Icons.manage_search,
                  label: "关键词匹配",
                  onPressed: _showKeywordsDialog,
                ),
            ],
          ),
          if (_tabIndex == 0)
            Expanded(child: _buildClientTab())
          else
            Expanded(child: _buildServerTab()),
        ]),
      ),
    );
  }

  // ── Client tab ──

  String? _localInstallPath(String appId) {
    if (appId.isEmpty || appId == "None" || appId == "null") return null;
    if (_commonDir == null) return null;
    for (final match in _matches) {
      if (match.appId == appId && match.installDir.isNotEmpty) {
        return _gameInstallPath(match);
      }
    }
    return null;
  }

  Future<void> _showEditDialog(PatchMatch m, {bool rulesOnly = false}) async {
    if (!_isAdmin) return;
    final api = context.read<GameProvider>().api;
    final localPath = _localInstallPath(m.appId);
    String? installPath;
    if (localPath != null) {
      try { installPath = await _checkedGamePath(_matches.firstWhere((game) => game.appId == m.appId)); } catch (_) {}
    }
    if (!mounted) return;
    final saved = await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          _PatchEditDialog(api: api, match: m, installPath: installPath, rulesOnly: rulesOnly),
    );
    if (saved != true || !mounted) return;
    _loadServerPatches();
    if (_tabIndex == 0) _scanAndCheck();
  }

  // ── Keywords dialog ──

  Future<void> _showKeywordsDialog() async {
    final api = context.read<GameProvider>().api;
    final updated = await showAppDialog<Map<String, dynamic>>(
        context: context,
        builder: (ctx) => _KeywordMatchDialog(
              loadKeywords: () => SteamService.getTypeKeywords(api),
            ));
    if (updated == null || !mounted) return;
    try {
      await SteamService.saveTypeKeywords(api, updated);
      _showMsg("关键词已保存");
    } catch (e) {
      _showMsg("保存失败: $e", error: true);
    }
  }

  // ── Badges & helpers ──

  static const _typeLabels = {
    "translation": "汉化",
    "voice": "音声",
    "story": "剧情",
    "extra": "额外",
    "misc": "其他"
  };
  static const _typeColors = {
    "translation": Colors.blue,
    "voice": Colors.purple,
    "story": Colors.orange,
    "extra": Colors.teal,
    "misc": Colors.grey
  };

  Widget _typeBadge(String? type) {
    final t = type ?? "misc";
    final label = _typeLabels[t] ?? "其他";
    final color = _typeColors[t] ?? Colors.grey;
    return Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
            color: color.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(4)),
        child: Text(label,
            style: TextStyle(
                fontSize: 10, fontWeight: FontWeight.w600, color: color[300])));
  }

  Widget _manifestBadge(String? status, {bool manualRules = false}) {
    final normalized = status == "confirmed" ? "confirmed" : "pending";
    return AppStatusPill(
      icon: normalized == "confirmed"
          ? Icons.verified_outlined
          : Icons.pending_actions_outlined,
      label: normalized == "confirmed"
          ? (manualRules ? "规则已配置" : "规则已确认")
          : (manualRules ? "规则待配置" : "规则待确认"),
      color: normalized == "confirmed" ? Colors.green : Colors.orange,
    );
  }

  Widget _patchRowAction({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    bool active = false,
    Color? activeColor,
  }) {
    final color = active
        ? (activeColor ?? Theme.of(context).colorScheme.primary)
        : subTextColor(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          child: Icon(icon, size: 19, color: color),
        ),
      ),
    );
  }

  Future<void> _togglePatchLock(String lookupKey, bool locked) async {
    final api = context.read<GameProvider>().api;
    setState(() => _lockedOverrides[lookupKey] = locked);
    try {
      await SteamService.updatePatch(
        api: api,
        appId: "",
        lookupKey: lookupKey,
        locked: locked,
      );
      await _loadServerPatches();
      if (mounted) setState(() => _lockedOverrides.remove(lookupKey));
    } catch (e) {
      if (!mounted) return;
      setState(() => _lockedOverrides.remove(lookupKey));
      _showMsg("锁定失败: $e", error: true);
    }
  }

  Widget _appIdChip(String appId) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
          color: Colors.blue.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(4)),
      child: Text("APP $appId",
          style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: Colors.blue[400])));

}
