/// Settings screen with menu-like sub-pages.

import "dart:async";
import "package:flutter/material.dart";
import '../widgets/app_dialog.dart';
import "package:file_picker/file_picker.dart";
import "package:provider/provider.dart";
import "../services/logged_http.dart" as http;
import "package:shared_preferences/shared_preferences.dart";
import "dart:convert";
import "dart:io" show Platform;

import "../providers/game_provider.dart";
import "../utils/source_icons.dart";
import "../utils/theme_utils.dart";
import "../utils/version.dart";
import "../services/api_client.dart";
import "../services/download_service.dart";
import '../services/download_layout.dart';
import "backup_screen.dart";
import "agent_screen.dart";
import "../services/agent_service.dart";
import "../widgets/agent_scan_progress.dart";
import '../widgets/task_progress_actions.dart';
import '../widgets/read_scraper_sources.dart';
import "../widgets/feedback_dialog.dart";
import "platform_categories_screen.dart";
import "../services/profile_service.dart";
import "../services/shortcut_service.dart";
import "../widgets/app_shell.dart";
import "beautify_screen.dart";
import "log_screen.dart";
import "profile_edit_screen.dart";
import 'server_update_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late ApiClient _api;
  bool _isAdmin = false;
  String _currentRole = "user";
  String _serverVersion = "";
  bool _profileChanged = false;

  @override
  void initState() {
    super.initState();
    _api = context.read<GameProvider>().api;
    _isAdmin = _api.cachedIsAdmin ?? false;
    _currentRole = _api.cachedRole ?? 'user';
    _loadIsAdmin();
    _loadServerVersion();
  }

  Future<void> _loadServerVersion() async {
    try {
      final resp = await http.get(Uri.parse("${_api.baseUrl}/api/health"));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (mounted) setState(() => _serverVersion = data["version"] ?? "");
      }
    } catch (_) {}
  }

  Future<void> _loadIsAdmin() async {
    final requestOrigin = _api.baseUrl;
    final generation = ApiClient.sessionGeneration;
    final prefs = await SharedPreferences.getInstance();
    var isAdmin = prefs.getBool("is_admin") ?? false;
    if (mounted)
      setState(() => _currentRole = prefs.getString("role") ?? "user");
    try {
      final resp = await http
          .get(
            Uri.parse("${_api.baseUrl}/api/auth/profile/me"),
            headers: _api.headers,
          )
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final username = data["username"]?.toString();
        isAdmin = data["is_admin"] == true;
        await ApiClient.persistSessionInfo(
          serverBaseUrl: requestOrigin, expectedGeneration: generation,
          userId: parseProfileUserId(data["id"]),
          username: username,
          isAdmin: isAdmin,
          role: data["role"]?.toString(),
          logScope: data["log_scope"]?.toString(),
        );
        if (generation != ApiClient.sessionGeneration || requestOrigin != _api.baseUrl) return;
        await activateLogContext(baseUrl: requestOrigin, profile: data);
        final ps = ProfileService();
        final profiles = await ps.loadProfiles();
        final index = await ps.getActiveIndex();
        if (index >= 0 && index < profiles.length) {
          profiles[index].username = username ?? profiles[index].username;
          final userId = parseProfileUserId(data["id"]);
          if (userId > 0) profiles[index].userId = userId;
          profiles[index].isAdmin = isAdmin;
          await ps.saveProfiles(profiles);
        }
      }
    } catch (_) {}
    if (!mounted || requestOrigin != _api.baseUrl || generation != ApiClient.sessionGeneration) return;
    setState(() => _isAdmin = isAdmin);
    if (isAdmin) await context.read<GameProvider>().updates.refresh(statusOnly: true);
  }

  @override
  Widget build(BuildContext context) {
    final updates = context.read<GameProvider>().updates;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AppBackdrop(
        child: Column(
          children: [
            AppPageHeader(
              showBack: true,
              leading: const Icon(Icons.settings_outlined, size: 26),
              title: "设置",
              subtitle: "管理客户端体验、下载、扫描和服务端权限",
              onBack: () => Navigator.pop(context, _profileChanged),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _sectionHeader("客户端", Icons.phone_android_outlined),
                  const SizedBox(height: 8),
                  _menuCard([
                    _menuItem(
                      Icons.person,
                      Colors.indigo,
                      "个人信息",
                      "修改用户名、密码、头像",
                      () async {
                        final changed = await Navigator.push<bool>(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const ProfileEditScreen()),
                        );
                        if (changed == true && mounted) {
                          _profileChanged = true;
                          await _loadIsAdmin();
                        }
                      },
                    ),
                    if (!Platform.isAndroid)
                      _menuItem(
                        Icons.window_outlined,
                        Colors.teal,
                        "窗口行为",
                        "关闭时最小化到托盘",
                        () => Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const _WindowBehaviorPage()),
                        ),
                      ),
                    _menuItem(
                      Icons.download_outlined,
                      Colors.green,
                      "下载设置",
                      "目录、并发数、限速",
                      () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const _DownloadSettingsPage(),
                        ),
                      ),
                    ),
                    _menuItem(
                      Icons.palette,
                      Colors.pink,
                      "美化",
                      "主题色",
                      () => Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => const BeautifyScreen()),
                      ),
                    ),
                    _menuItem(
                      Icons.bug_report,
                      Colors.grey,
                      "日志",
                      "查看客户端运行日志",
                      () => Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const LogScreen()),
                      ),
                    ),
                  ]),
                  const SizedBox(height: 24),
                  _sectionHeader("服务端", Icons.dns_outlined),
                  const SizedBox(height: 8),
                  ListenableBuilder(listenable: updates, builder: (context, _) => _menuCard([
                    if (_isAdmin)
                      _menuItem(Icons.auto_awesome, Colors.deepPurple, "智能体", "模型、独立代理、游戏与补丁偏好、任务记录",
                        () => Navigator.push(context, MaterialPageRoute(builder: (_) => AgentScreen(api: _api)))),
                    _menuItem(
                      Icons.manage_search,
                      Colors.blue,
                      "扫描设置",
                      "根目录、刮削源、扫描选项",
                      () {
                        if (!_isAdmin) {
                          showPermissionFeedback(context, '扫描设置');
                          return;
                        }
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => _ScanSettingsPage(api: _api)),
                        );
                      },
                    ),
                    _menuItem(
                      Icons.category_outlined,
                      Colors.teal,
                      "分类管理",
                      "自定义平台分类与识别规则",
                      () {
                        if (!_isAdmin) {
                          showPermissionFeedback(context, '分类管理');
                          return;
                        }
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) =>
                                  PlatformCategoriesScreen(
                                    api: _api,
                                    initial: context.read<GameProvider>().platforms,
                                  )),
                        );
                      },
                    ),
                    _menuItem(Icons.people, Colors.purple, "用户管理", "管理全部用户",
                        () {
                      if (!_isAdmin) {
                        showPermissionFeedback(context, '用户管理');
                        return;
                      }
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => _UserManagePage(api: _api)),
                      );
                    }),
                    _menuItem(
                      Icons.backup_rounded,
                      Colors.orange,
                      "备份与恢复",
                      "导出、下载与恢复服务端备份",
                      () {
                        if (!_isAdmin) {
                          showPermissionFeedback(context, '备份与恢复');
                          return;
                        }
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => BackupScreen(api: _api)),
                        );
                      },
                    ),
                    if (_isAdmin && updates.visible)
                      _menuItem(
                        Icons.system_update_alt_rounded,
                        Theme.of(context).colorScheme.primary,
                        '服务端更新',
                        updates.running ? updates.task!.message
                            : updates.deployment == 'docker' ? 'Docker 宿主机更新说明'
                            : !updates.supported ? '查看首次启用说明'
                            : updates.available && updates.target?.channel == updates.channel
                                ? '有新版本 · ${updates.target!.version}' : '检查版本、切换更新通道',
                        () async {
                          await Navigator.push(context, MaterialPageRoute(
                            builder: (_) => ServerUpdateScreen(service: updates),
                          ));
                          if (mounted && updates.current) await _loadServerVersion();
                        },
                      ),
                  ])),
                  const SizedBox(height: 32),
                  _buildStatusSummary(),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  static Color _dimColor(BuildContext c) => hintColor(c);
  static Color _boldColor(BuildContext c) => sectionTextColor(c);

  Widget _buildStatusSummary() {
    final clientColor = versionChannelColor(context, appVersion);
    final serverValue =
        _serverVersion.isNotEmpty ? versionLabel(_serverVersion) : "未知";
    final serverColor = _serverVersion.isEmpty
        ? hintColor(context)
        : versionChannelColor(context, _serverVersion);
    final roleColor = _isAdmin ? Colors.purple : Colors.grey;

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 560) {
          return AppSurface(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Column(
              children: [
                _statusRow(
                  icon: Icons.phone_android_outlined,
                  label: "客户端",
                  value: appVersionLabel,
                  color: clientColor,
                ),
                Divider(height: 1, color: cardBorder(context)),
                _statusRow(
                  icon: Icons.dns_outlined,
                  label: "服务端",
                  value: serverValue,
                  color: serverColor,
                ),
                Divider(height: 1, color: cardBorder(context)),
                _statusRow(
                  icon: _isAdmin
                      ? Icons.admin_panel_settings_outlined
                      : Icons.person_outline,
                  label: "权限",
                  value: _isAdmin ? "管理员" : "普通用户",
                  color: roleColor,
                ),
              ],
            ),
          );
        }

        return AppSurface(
          padding: const EdgeInsets.all(12),
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 10,
            runSpacing: 10,
            children: [
              AppStatusPill(
                icon: Icons.phone_android_outlined,
                label: "客户端 $appVersionLabel",
                color: clientColor,
              ),
              AppStatusPill(
                icon: Icons.dns_outlined,
                label: "服务端 $serverValue",
                color: serverColor,
              ),
              AppStatusPill(
                icon: _isAdmin
                    ? Icons.admin_panel_settings_outlined
                    : Icons.person_outline,
                label: _isAdmin ? "管理员" : "普通用户",
                color: roleColor,
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _statusRow({
    required IconData icon,
    required String label,
    required String value,
    required Color color,
  }) {
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(AppRadius.sm),
            ),
            child: Icon(icon, size: 17, color: color),
          ),
          const SizedBox(width: 10),
          Text(
            label,
            style: AppText.bodySmall.copyWith(
              color: subTextColor(context),
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              style: AppText.bodySmall.copyWith(
                color: color,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(String title, IconData icon) => Row(
        children: [
          Icon(icon, size: 18, color: _dimColor(context)),
          const SizedBox(width: 6),
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: _boldColor(context),
            ),
          ),
        ],
      );

  Widget _menuCard(List<Widget> children) => AppSurface(
        padding: EdgeInsets.zero,
        radius: AppRadius.lg,
        child: Column(
          children: children.asMap().entries.map((e) {
            final isLast = e.key == children.length - 1;
            return Column(
              children: [
                e.value,
                if (!isLast)
                  Divider(height: 1, indent: 60, color: cardBorder(context)),
              ],
            );
          }).toList(),
        ),
      );

  Widget _menuItem(
    IconData icon,
    Color color,
    String title,
    String subtitle,
    VoidCallback onTap,
  ) {
    return _SettingsMenuItem(
      icon: icon,
      color: color,
      title: title,
      subtitle: subtitle,
      onTap: onTap,
    );
  }
}

class _SettingsMenuItem extends StatefulWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _SettingsMenuItem({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  State<_SettingsMenuItem> createState() => _SettingsMenuItemState();
}

class _SettingsMenuItemState extends State<_SettingsMenuItem> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = _pressed || _hovered;
    final radius = BorderRadius.circular(AppRadius.lg);
    return Material(
      type: MaterialType.transparency,
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: radius,
        onTap: widget.onTap,
        onHover: (value) => setState(() => _hovered = value),
        onHighlightChanged: (value) => setState(() => _pressed = value),
        child: AnimatedContainer(
          duration: AppMotion.fast,
          curve: AppMotion.curve,
          decoration: BoxDecoration(
            color: active
                ? cs.primary.withValues(alpha: _pressed ? 0.12 : 0.06)
                : Colors.transparent,
            borderRadius: radius,
            border: Border.all(
              color: _hovered
                  ? cs.primary.withValues(alpha: 0.20)
                  : Colors.transparent,
            ),
          ),
          child: AnimatedContainer(
            duration: AppMotion.fast,
            curve: AppMotion.curve,
            transform: Matrix4.translationValues(0, _hovered ? -1 : 0, 0),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color:
                          widget.color.withValues(alpha: active ? 0.18 : 0.12),
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                    child: Icon(widget.icon,
                        size: 20, color: widget.color.withValues(alpha: 0.9)),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title,
                          style: AppText.body.copyWith(
                            fontWeight: FontWeight.w500,
                            color: active ? cs.primary : null,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          widget.subtitle,
                          style:
                              AppText.label.copyWith(color: hintColor(context)),
                        ),
                      ],
                    ),
                  ),
                  AnimatedSlide(
                    offset: _hovered ? const Offset(0.18, 0) : Offset.zero,
                    duration: AppMotion.fast,
                    curve: AppMotion.curve,
                    child: Icon(
                      Icons.chevron_right,
                      color: active ? cs.primary : Colors.grey[600],
                      size: 20,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ── Download Settings Sub-Page ──
class _DownloadSettingsPage extends StatefulWidget {
  const _DownloadSettingsPage();
  @override
  State<_DownloadSettingsPage> createState() => _DownloadSettingsPageState();
}

class _DownloadSettingsPageState extends State<_DownloadSettingsPage> {
  String _downloadDir = "";
  DownloadLayout _layout = DownloadLayout.server;
  String _shortcutDir = "";
  int _maxConcurrent = 3;
  final _speedCtrl = TextEditingController();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _speedCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final service = DownloadService();
    final dir = await service.downloadDir;
    final maxConcurrent = await service.maxConcurrentDownloads;
    final speedLimit = await service.downloadSpeedLimitKbps;
    final layout = await DownloadLayout.load();
    await ShortcutService.loadCustomDesktopDir();
    if (!mounted) return;
    setState(() {
      _downloadDir = dir;
      _layout = layout;
      _shortcutDir = ShortcutService.customDesktopDir ?? "";
      _maxConcurrent = maxConcurrent;
      _speedCtrl.text = speedLimit > 0 ? "$speedLimit" : "";
      _loading = false;
    });
  }

  Future<void> _changeDir() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: "选择下载目录",
    );
    if (result == null) return;
    try {
      await DownloadService().setDownloadDir(result);
      if (mounted) setState(() => _downloadDir = result);
    } catch (e) {
      if (mounted) _toast(context, "保存下载目录失败: $e");
    }
  }

  Future<void> _changeShortcutDir() async {
    final result = await FilePicker.platform.getDirectoryPath(
      dialogTitle: "选择快捷方式存放目录",
    );
    if (result == null) return;
    await ShortcutService.setCustomDesktopDir(result);
    if (mounted) setState(() => _shortcutDir = result);
  }

  Future<void> _changeMaxConcurrent(int value) async {
    await DownloadService().setMaxConcurrentDownloads(value);
    if (mounted) setState(() => _maxConcurrent = value);
  }

  Future<void> _saveSpeedLimit() async {
    final text = _speedCtrl.text.trim();
    final value = text.isEmpty ? 0 : int.tryParse(text);
    if (value == null || value < 0) {
      _toast(context, "请输入有效的限速数值");
      return;
    }
    await DownloadService().setDownloadSpeedLimitKbps(value);
    if (mounted)
      _toast(context, value > 0 ? "下载限速已设置为 $value KB/s" : "下载限速已关闭");
  }

  @override
  Widget build(BuildContext context) => AppScaffold(
        title: "下载设置",
        subtitle: "管理下载目录、快捷方式、并发数和速度限制",
        leading: const Icon(Icons.download_outlined, size: 24),
        scrollable: false,
        padding: EdgeInsets.zero,
        child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _sectionTitle("下载目录"),
                  Container(
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(
                        _loading ? '' : _downloadDir.isEmpty ? "未设置" : _downloadDir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: TextButton.icon(
                        onPressed: _loading ? null : _changeDir,
                        icon: const Icon(Icons.edit, size: 16),
                        label: const Text("更改"),
                      ),
                    ),
                  ),
                  ListTile(
                    title: const Text('安装目录结构'),
                    subtitle: Text(_loading ? '' : _layout == DownloadLayout.server ? '保留所选版本在游戏库中的相对路径' : '使用游戏资料中的会社名和作品名'),
                    trailing: DropdownButton<DownloadLayout>(
                      value: _loading ? null : _layout,
                      items: [for (final option in DownloadLayout.values) DropdownMenuItem(value: option, child: Text(option.label))],
                      onChanged: _loading ? null : (value) async {
                        if (value == null) return;
                        try {
                          await value.save();
                          if (mounted) setState(() => _layout = value);
                        } catch (e) {
                          if (context.mounted) await showFeedbackDialog(context, '$e', title: '保存下载设置失败', error: true);
                        }
                      },
                    ),
                  ),
                  if (Platform.isWindows) ...[
                    const SizedBox(height: 12),
                    Container(
                      decoration: BoxDecoration(
                        color: cardBg(context),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: cardBorder(context)),
                      ),
                      child: ListTile(
                        leading: const Icon(Icons.desktop_windows),
                        title: Text(
                          _loading ? '' : _shortcutDir.isEmpty ? "桌面" : _shortcutDir,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: const Text("快捷方式存放目录"),
                        trailing: TextButton.icon(
                          onPressed: _loading ? null : _changeShortcutDir,
                          icon: const Icon(Icons.edit, size: 16),
                          label: const Text("更改"),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  _sectionTitle("下载性能"),
                  Container(
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: Column(
                      children: [
                        ListTile(
                          leading: const Icon(Icons.queue),
                          title: const Text("最大同时下载数"),
                          subtitle: const Text("最高 10 个任务"),
                          trailing: DropdownButton<int>(
                            value: _loading ? null : _maxConcurrent,
                            underline: const SizedBox(),
                            items: List.generate(10, (i) => i + 1)
                                .map(
                                  (v) => DropdownMenuItem(
                                      value: v, child: Text("$v")),
                                )
                                .toList(),
                            onChanged: _loading ? null : (v) {
                              if (v != null) _changeMaxConcurrent(v);
                            },
                          ),
                        ),
                        Divider(height: 1, color: cardBorder(context)),
                        ListTile(
                          leading: const Icon(Icons.speed),
                          title: const Text("下载限速"),
                          subtitle: const Text("留空或 0 表示不限速"),
                          trailing: SizedBox(
                            width: 132,
                            child: TextField(
                              controller: _speedCtrl,
                              enabled: !_loading,
                              textAlign: TextAlign.end,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                suffixText: "KB/s",
                                isDense: true,
                              ),
                              onSubmitted: (_) => _saveSpeedLimit(),
                            ),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton(
                              onPressed: _loading ? null : _saveSpeedLimit,
                              child: const Text("保存限速"),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_loading) const PagePending(label: '正在读取下载设置'),
                ],
              ),
      );

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          t,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      );
}

class _SourceDirectoryDialog extends StatefulWidget {
  final List<Map<String, dynamic>> fileSources;
  final String purposeLabel;
  final bool patchRoot;
  final Map<String, dynamic>? initial;
  const _SourceDirectoryDialog({
    required this.fileSources,
    required this.purposeLabel,
    this.patchRoot = false,
    this.initial,
  });

  @override
  State<_SourceDirectoryDialog> createState() => _SourceDirectoryDialogState();
}

class _SourceDirectoryDialogState extends State<_SourceDirectoryDialog> {
  String _sourceType = "local";
  int? _sourceId;
  String _analysisMode = "auto";
  final _pathCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial != null) {
      _sourceType = initial["source_type"]?.toString() == "openlist"
          ? "openlist"
          : "local";
      _sourceId = initial["source_id"] as int?;
      final initialMode = initial["analysis_mode"]?.toString();
      _analysisMode = initialMode == "manual" ||
              (initialMode == null && _sourceType == "openlist")
          ? "manual"
          : "auto";
      _pathCtrl.text =
          (initial["source_path"] ?? initial["path"] ?? "").toString();
    }
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    super.dispose();
  }

  Widget _analysisModeCard({
    required String title,
    required List<Widget> children,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: AppText.bodySmall.copyWith(color: Colors.grey)),
        const SizedBox(height: 8),
        AppTileGroup(child: Column(children: children)),
      ],
    );
  }

  Widget _localPatchAnalysisSelector() {
    return _analysisModeCard(
      title: "补丁规则模式",
      children: [
        RadioListTile<String>(
          value: "auto",
          groupValue: _analysisMode,
          onChanged: (value) =>
              setState(() => _analysisMode = value ?? "auto"),
          dense: true,
          title: const Text("自动分析压缩包"),
          subtitle: Text(
            "适合服务端本地目录，可读取目录树并推荐规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
        RadioListTile<String>(
          value: "manual",
          groupValue: _analysisMode,
          onChanged: (value) =>
              setState(() => _analysisMode = value ?? "manual"),
          dense: true,
          title: const Text("手动配置规则"),
          subtitle: Text(
            "不扫描压缩包目录树，按补丁说明手写注入规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
      ],
    );
  }

  Widget _openListPatchStorageSelector() {
    return _analysisModeCard(
      title: "OpenList 存储类型",
      children: [
        RadioListTile<String>(
          value: "auto",
          groupValue: _analysisMode,
          onChanged: (value) =>
              setState(() => _analysisMode = value ?? "auto"),
          dense: true,
          title: const Text("本地映射"),
          subtitle: Text(
            "OpenList 挂载的是服务端本地磁盘，可以读取压缩包目录树并自动推荐规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
        RadioListTile<String>(
          value: "manual",
          groupValue: _analysisMode,
          onChanged: (value) =>
              setState(() => _analysisMode = value ?? "manual"),
          dense: true,
          title: const Text("网盘"),
          subtitle: Text(
            "OpenList 挂载的是云盘或远程存储，不下载整包探测目录，只手写注入规则。",
            style: AppText.bodySmall.copyWith(color: Colors.grey),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final openListSources =
        widget.fileSources.where((s) => s["type"] == "openlist").toList();
    final selectedSourceId =
        openListSources.any((s) => s["id"] == _sourceId) ? _sourceId : null;
    final localLabel =
        widget.patchRoot ? "服务端本地补丁库" : "\u672c\u5730\u6587\u4ef6\u6e90";
    final openListLabel = widget.patchRoot ? "OpenList 补丁库" : "OpenList";
    return AlertDialog(
      title: Text("${widget.initial == null ? "\u6dfb\u52a0" : "\u7f16\u8f91"}${widget.purposeLabel}\u76ee\u5f55"),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: SegmentedButton<String>(
                  segments: [
                    ButtonSegment(
                      value: "local",
                      label: Text(localLabel),
                      icon: const Icon(Icons.folder_outlined),
                    ),
                    ButtonSegment(
                      value: "openlist",
                      label: Text(openListLabel),
                      icon: const Icon(Icons.cloud_outlined),
                    ),
                  ],
                  selected: {_sourceType},
                  onSelectionChanged: (v) => setState(() {
                    _sourceType = v.first;
                    if (widget.patchRoot) {
                      _analysisMode =
                          _sourceType == "openlist" ? "manual" : "auto";
                    }
                    if (_sourceType == "openlist" &&
                        _sourceId == null &&
                        openListSources.isNotEmpty) {
                      _sourceId = openListSources.first["id"] as int;
                    }
                  }),
                ),
              ),
              const SizedBox(height: 20),
              if (_sourceType == "openlist") ...[
                if (openListSources.isEmpty)
                  Text(
                    "\u8bf7\u5148\u6dfb\u52a0 OpenList \u670d\u52a1\u5668",
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  )
                else
                  DropdownButtonFormField<int>(
                    value: selectedSourceId,
                    decoration: const InputDecoration(
                      labelText: "OpenList \u670d\u52a1\u5668",
                    ),
                    items: openListSources
                        .map(
                          (s) => DropdownMenuItem<int>(
                            value: s["id"] as int,
                            child: Text(
                              (s["name"] ?? s["base_url"] ?? "OpenList")
                                  .toString(),
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) => setState(() => _sourceId = v),
                  ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: _pathCtrl,
                decoration: InputDecoration(
                  labelText: _sourceType == "openlist"
                      ? (widget.patchRoot ? "OpenList 补丁目录" : "\u8fdc\u7a0b\u76ee\u5f55")
                      : (widget.patchRoot ? "服务端本地补丁目录" : "\u670d\u52a1\u7aef\u672c\u5730\u76ee\u5f55"),
                  hintText: _sourceType == "openlist"
                      ? (widget.patchRoot ? "/Patches" : "/Games")
                      : (widget.patchRoot ? "/steam_patch" : "/data/games"),
                ),
              ),
              if (widget.patchRoot) ...[
                const SizedBox(height: 16),
                if (_sourceType == "openlist")
                  _openListPatchStorageSelector()
                else
                  _localPatchAnalysisSelector(),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("\u53d6\u6d88"),
        ),
        FilledButton(
          onPressed: () {
            final path = _pathCtrl.text.trim();
            if (path.isEmpty) return;
            final payload = <String, dynamic>{
              "source_type": _sourceType,
              "path": path,
            };
            if (widget.patchRoot) {
              payload["analysis_mode"] = _analysisMode;
            }
            if (_sourceType == "openlist") {
              if (_sourceId == null) return;
              payload["source_id"] = _sourceId;
            }
            Navigator.pop(context, payload);
          },
          child: const Text("\u4fdd\u5b58"),
        ),
      ],
    );
  }
}

class _OpenListSourceDialog extends StatefulWidget {
  final Map<String, dynamic>? initial;
  const _OpenListSourceDialog({this.initial});

  @override
  State<_OpenListSourceDialog> createState() => _OpenListSourceDialogState();
}

class _OpenListSourceDialogState extends State<_OpenListSourceDialog> {
  final _nameCtrl = TextEditingController(text: "OpenList");
  final _baseUrlCtrl = TextEditingController();
  final _usernameCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial != null) {
      _nameCtrl.text = initial["name"]?.toString() ?? "OpenList";
      _baseUrlCtrl.text = initial["base_url"]?.toString() ?? "";
      _usernameCtrl.text = initial["username"]?.toString() ?? "";
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _baseUrlCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        widget.initial == null
            ? "\u6dfb\u52a0 OpenList \u670d\u52a1\u5668"
            : "\u7f16\u8f91 OpenList \u670d\u52a1\u5668",
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _nameCtrl,
                decoration: const InputDecoration(labelText: "\u540d\u79f0"),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _baseUrlCtrl,
                decoration: const InputDecoration(
                  labelText: "OpenList \u5730\u5740",
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _usernameCtrl,
                decoration: const InputDecoration(
                  labelText: "用户名（留空则使用访客模式）",
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _passwordCtrl,
                decoration: InputDecoration(
                  labelText: widget.initial == null ? "密码" : "密码（留空则保持不变）",
                ),
                obscureText: true,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text("\u53d6\u6d88"),
        ),
        FilledButton(
          onPressed: () {
            final name = _nameCtrl.text.trim();
            final baseUrl = _baseUrlCtrl.text.trim();
            final username = _usernameCtrl.text.trim();
            if (baseUrl.isEmpty) return;
            final payload = <String, dynamic>{
              "name": name.isEmpty ? "OpenList" : name,
              "type": "openlist",
              "base_url": baseUrl,
              "username": username,
            };
            if (widget.initial == null || _passwordCtrl.text.isNotEmpty) {
              payload["password"] = _passwordCtrl.text;
            }
            Navigator.pop(context, payload);
          },
          child: const Text("\u4fdd\u5b58"),
        ),
      ],
    );
  }
}

// ── Scan Settings Sub-Page ──
class _ScanSettingsPage extends StatefulWidget {
  final ApiClient api;
  const _ScanSettingsPage({required this.api});
  @override
  State<_ScanSettingsPage> createState() => _ScanSettingsPageState();
}

class _ScanSettingsPageState extends State<_ScanSettingsPage> {
  static const _defaultScraperOrder = [
    "hikarinagi",
    "vndb_kana",
    "bangumi",
    "steam",
    "nextmoe",
  ];
  static const _scraperLabels = {
    "vndb_kana": "VNDB",
    "bangumi": "Bangumi",
    "steam": "Steam",
    "hikarinagi": "Hikarinagi",
    "nextmoe": "NextMoe",
  };
  static const _hikarinagiScopes = ["catalog:full", "catalog:read"];
  List<String> _scraperOrder = List<String>.from(_defaultScraperOrder);
  List<Map<String, dynamic>> _roots = [];
  List<Map<String, dynamic>> _patchRoots = [];
  List<Map<String, dynamic>> _fileSources = [];
  bool _rootsPending = true;
  bool _patchRootsPending = true;
  bool _sourcesPending = true;
  bool _optionsPending = true;
  bool _scrapersPending = true;
  int _scanDepth = 2;
  bool _autoScan = false;
  int _interval = 24;
  bool _loading = false;
  Map<String, dynamic>? _scanStatus;
  Timer? _scanStatusTimer;
  bool _scanStatusRequestInFlight = false;
  bool _agentScanActive = false;
  int _agentProgressRevision = 0;
  Map<String, dynamic>? _scrapeJob;
  bool _scraping = false;
  int? _polledJobId;
  DateTime? _lastScrapeLookup;
  bool _scrapeAfterScan = false;
  String? _chainScanId;
  (int, int)? _chainScope;
  bool _testingHikarinagi = false;
  bool _testingNextMoe = false;
  final Set<int> _testingOpenListSources = {};
  // Scraper sources
  final _sources = {
    "vndb_kana": true,
    "bangumi": true,
    "steam": true,
    "hikarinagi": true,
    "nextmoe": false,
  };
  final _keys = {
    "vndb_token": TextEditingController(),
    "hikarinagi_client_id": TextEditingController(),
    "hikarinagi_client_secret": TextEditingController(),
    "hikarinagi_scope": TextEditingController(text: "catalog:full"),
    "nextmoe_api_key": TextEditingController(),
    "proxy": TextEditingController(),
  };

  @override
  void initState() {
    super.initState();
    _loadRoots().whenComplete(() {
      if (mounted) setState(() => _rootsPending = false);
    });
    _loadPatchRoots().whenComplete(() {
      if (mounted) setState(() => _patchRootsPending = false);
    });
    _loadFileSources().whenComplete(() {
      if (mounted) setState(() => _sourcesPending = false);
    });
    _loadScanSettings().whenComplete(() {
      if (mounted) setState(() => _optionsPending = false);
    });
    _loadScraperSettings().whenComplete(() {
      if (mounted) setState(() => _scrapersPending = false);
    });
    _startScanStatusPolling();
  }

  Future<void> _loadRoots() async {
    if (!mounted) return;
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/roots"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200) {
        if (!mounted) return;
        final roots = (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
        setState(() => _roots = roots);
      }
    } catch (_) {}
  }

  Future<void> _loadPatchRoots() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/steam/patch-roots"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200 && mounted)
        setState(
          () => _patchRoots =
              (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>(),
        );
    } catch (_) {}
  }

  Future<void> _loadFileSources() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/file-sources"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200 && mounted)
        setState(
          () => _fileSources =
              (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>(),
        );
    } catch (_) {}
  }

  Future<void> _loadScanSettings() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/settings/scan"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (mounted)
          setState(() {
            _autoScan = data["auto_scan"] ?? false;
            _interval = data["scan_interval"] ?? 24;
            _scanDepth = _coerceScanDepth(
              data["scan_depth"],
              data["scan_structure"],
            );
          });
      }
    } catch (_) {}
  }

  Future<void> _saveScanSettings() async {
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/settings/scan"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "auto_scan": _autoScan,
          "scan_interval": _interval,
          "scan_structure": _structureFromDepth(_scanDepth),
          "scan_depth": _scanDepth,
        }),
      );
      if (resp.statusCode != 200) {
        if (mounted) _toast(context, "保存扫描设置失败 (${resp.statusCode})");
      }
    } catch (e) {
      if (mounted) _toast(context, "保存扫描设置失败: $e");
    }
  }

  int _coerceScanDepth(dynamic value, dynamic structure) {
    final parsed = value is int ? value : int.tryParse(value?.toString() ?? "");
    return (parsed ?? _depthFromStructure(structure)).clamp(0, 8).toInt();
  }

  int _depthFromStructure(dynamic value) {
    return switch (value?.toString()) {
      "flat" => 0,
      "game_only" => 1,
      _ => 2,
    };
  }

  String _structureFromDepth(int depth) {
    if (depth <= 0) return "flat";
    if (depth == 1) return "game_only";
    return "company_game";
  }

  String _scanDepthLabel(int depth) {
    if (depth <= 0) return "根目录 -> 压缩包";
    if (depth == 1) return "根目录 -> 游戏 -> 压缩包";
    if (depth == 2) return "根目录 -> 会社 -> 游戏 -> 压缩包";
    if (depth == 3) return "根目录 -> 分类 -> 会社 -> 游戏 -> 压缩包";
    return "根目录 -> ... -> 分类 -> 会社 -> 游戏 -> 压缩包";
  }

  String _responseMessage(http.Response resp) {
    try {
      final data = jsonDecode(resp.body);
      if (data is Map && data["detail"] != null)
        return data["detail"].toString();
      if (data is Map && data["message"] != null)
        return data["message"].toString();
    } catch (_) {}
    return resp.body.isNotEmpty ? resp.body : "HTTP ${resp.statusCode}";
  }

  Future<void> _saveOpenListSource({Map<String, dynamic>? initial}) async {
    final payload = await showAppDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => _OpenListSourceDialog(initial: initial),
    );
    if (payload == null) return;
    final id = initial?["id"] as int?;
    final uri = id == null
        ? Uri.parse("${widget.api.baseUrl}/api/file-sources")
        : Uri.parse("${widget.api.baseUrl}/api/file-sources/$id");
    final resp = id == null
        ? await http.post(
            uri,
            headers: {
              "Content-Type": "application/json",
              ...widget.api.headers,
            },
            body: jsonEncode(payload),
          )
        : await http.put(
            uri,
            headers: {
              "Content-Type": "application/json",
              ...widget.api.headers,
            },
            body: jsonEncode(payload),
          );
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      await _loadFileSources();
    } else if (mounted) {
      _toast(
        context,
        "\u4fdd\u5b58 OpenList \u670d\u52a1\u5668\u5931\u8d25: ${_responseMessage(resp)}",
      );
    }
  }

  Future<void> _testOpenListSource(int sourceId) async {
    if (_testingOpenListSources.contains(sourceId)) return;
    setState(() => _testingOpenListSources.add(sourceId));
    final stopwatch = Stopwatch()..start();
    try {
      final resp = await http
          .post(
            Uri.parse("${widget.api.baseUrl}/api/file-sources/test"),
            headers: {
              "Content-Type": "application/json",
              ...widget.api.headers,
            },
            body: jsonEncode({"source_id": sourceId, "path": "/"}),
          )
          .timeout(const Duration(seconds: 25));
      stopwatch.stop();
      if (!mounted) return;
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        _toast(context, "OpenList 连接正常（${stopwatch.elapsedMilliseconds}ms）");
      } else {
        _toast(context, "OpenList 连接失败: ${_responseMessage(resp)}");
      }
    } catch (e) {
      stopwatch.stop();
      if (mounted) _toast(context, "OpenList 连接失败: $e");
    } finally {
      if (mounted) {
        setState(() => _testingOpenListSources.remove(sourceId));
      }
    }
  }

  Future<void> _addDirectory({required bool patchRoot}) async {
    final payload = await showAppDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => _SourceDirectoryDialog(
        fileSources: _fileSources,
        purposeLabel:
            patchRoot ? "Steam \u8865\u4e01\u5e93" : "\u6e38\u620f\u5e93",
        patchRoot: patchRoot,
      ),
    );
    if (payload == null) return;
    final endpoint = patchRoot ? "/api/steam/patch-roots" : "/api/roots";
    final resp = await http.post(
      Uri.parse("${widget.api.baseUrl}$endpoint"),
      headers: {"Content-Type": "application/json", ...widget.api.headers},
      body: jsonEncode(payload),
    );
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      await _loadFileSources();
      if (patchRoot) {
        await _loadPatchRoots();
      } else {
        await _loadRoots();
      }
    } else if (mounted) {
      _toast(
        context,
        "\u6dfb\u52a0\u76ee\u5f55\u5931\u8d25: ${_responseMessage(resp)}",
      );
    }
  }

  Future<void> _editDirectory(
    Map<String, dynamic> item, {
    required bool patchRoot,
  }) async {
    final payload = await showAppDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => _SourceDirectoryDialog(
        fileSources: _fileSources,
        purposeLabel:
            patchRoot ? "Steam \u8865\u4e01\u5e93" : "\u6e38\u620f\u5e93",
        patchRoot: patchRoot,
        initial: item,
      ),
    );
    if (payload == null) return;
    final endpoint = patchRoot ? "/api/steam/patch-roots" : "/api/roots";
    final resp = await http.put(
      Uri.parse("${widget.api.baseUrl}$endpoint/${item["id"]}"),
      headers: {"Content-Type": "application/json", ...widget.api.headers},
      body: jsonEncode(payload),
    );
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      if (patchRoot) {
        await _loadPatchRoots();
      } else {
        await _loadRoots();
      }
    } else if (mounted) {
      _toast(
        context,
        "\u4fdd\u5b58\u76ee\u5f55\u5931\u8d25: ${_responseMessage(resp)}",
      );
    }
  }

  Future<void> _delRoot(int id) async {
    await http.delete(
      Uri.parse("${widget.api.baseUrl}/api/roots/$id"),
      headers: widget.api.headers,
    );
    _loadRoots();
  }

  Future<void> _delPatchRoot(int id) async {
    await http.delete(
      Uri.parse("${widget.api.baseUrl}/api/steam/patch-roots/$id"),
      headers: widget.api.headers,
    );
    _loadPatchRoots();
  }

  Future<void> _scanAndScrapeNow() async {
    if (_loading) return;
    final scope = widget.api.sessionScope;
    setState(() => _loading = true);
    try {
      final mode = await chooseScanMode(context, widget.api, 'game');
      if (mode == null || !mounted || scope != widget.api.sessionScope) return;
      if (mode == 'agent') {
        await _startAgentScan();
        return;
      }
      final sources = await readScraperSources(context, widget.api);
      if (sources == null || !mounted || scope != widget.api.sessionScope) return;
      if (sources.enabled.isEmpty) {
        _toast(context, "请先启用至少一个刮削源");
        return;
      }
      setState(() => _scrapeJob = null);
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/roots/refresh-all"),
        headers: widget.api.headers,
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception(_responseMessage(resp));
      }
      await _loadRoots();
      if (!mounted || scope != widget.api.sessionScope) return;
      _chainScanId = (jsonDecode(resp.body) as Map)['run_id'] as String?;
      _chainScope = scope;
      _scrapeAfterScan = true;
      _startScanStatusPolling();
      if (mounted) _toast(context, "扫描已触发，完成后会自动刮削");
    } catch (e) {
      _scrapeAfterScan = false;
      if (mounted) _toast(context, "扫描启动失败: $e");
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _clearAndRescan() async {
    String? mode;
    try {
      mode = await chooseScanMode(context, widget.api, 'game');
    } catch (e) {
      if (mounted) await showFeedbackDialog(context, '$e', error: true);
      return;
    }
    if (mode == null || !mounted) return;
    final confirmed = await confirmDestructiveAction(context, section: '游戏库　/　扫描',
        title: mode == 'agent' ? "清空并使用智能体重扫？" : "清空游戏库并重新扫描？",
        action: '清空并重扫', message:
          "将清理可重建的扫描条目、版本、分类关联和刮削数据，保留手动条目、名称锁定和元数据锁定条目。\n\n"
          "不会删除本地或网盘文件、游戏库目录设置和 Steam 补丁库设置。清理提交后，停止任务只会停止重建，不会撤销清理。\n\n"
          "本次方式：${mode == 'agent' ? '智能体优先，常规扫描兜底' : '常规扫描'}。",
    );
    if (confirmed != true || !mounted) return;

    try {
      if (mode == 'agent') {
        await _startAgentScan(clearExisting: true);
        return;
      }
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/roots/clear-and-refresh"),
        headers: widget.api.headers,
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw Exception(_responseMessage(resp));
      }
      if ((jsonDecode(resp.body) as Map)['status'] == 'cancelled') {
        if (mounted) await showFeedbackDialog(context, '扫描已停止，未提交清理');
        return;
      }
      await _loadRoots();
      _startScanStatusPolling();
      if (mounted) _toast(context, "常规重扫已排队，验证所有根目录后才会重建条目");
    } catch (e) {
      if (!mounted) return;
      await showFeedbackDialog(context, '$e', error: true);
    }
  }

  Future<void> _startAgentScan({bool clearExisting = false}) async {
    setState(() => _loading = true);
    try {
      await AgentService(widget.api).request('POST', '/jobs', {
        'kind': 'game',
        if (clearExisting) 'clear_existing': true,
      });
      if (!mounted) return;
      setState(() {
        _scrapeAfterScan = false;
        _agentScanActive = true;
        _agentProgressRevision++;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startScanStatusPolling() {
    _scanStatusTimer?.cancel();
    unawaited(_loadScanStatus());
    _scanStatusTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _loadScanStatus(),
    );
  }

  Future<void> _loadScanStatus() async {
    if (_scanStatusRequestInFlight || !mounted) return;
    _scanStatusRequestInFlight = true;
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/roots/scan-status"),
        headers: widget.api.headers,
      );
      if (resp.statusCode != 200 || !mounted) {
        if (resp.statusCode >= 400 && mounted) {
          _scanStatusTimer?.cancel();
          _scanStatusTimer = null;
        }
        return;
      }
      final status = jsonDecode(resp.body) as Map<String, dynamic>;
      setState(() => _scanStatus = status);
      final state = status["status"]?.toString();
      final lastLookup = _lastScrapeLookup;
      if (!_scraping && _polledJobId == null && (lastLookup == null || DateTime.now().difference(lastLookup).inSeconds >= 10)) {
        _lastScrapeLookup = DateTime.now();
        unawaited(_checkActiveJob());
      }
      if (!taskActive(state)) {
        final wasWaitingForScrape = _scrapeAfterScan;
        final shouldScrape = wasWaitingForScrape && _chainScope == widget.api.sessionScope && state == "completed" && _chainScanId == status['run_id'];
        _scrapeAfterScan = false;
        if (shouldScrape) {
          unawaited(_startBatchScrape(afterScan: _chainScanId));
        } else if (wasWaitingForScrape && state == "failed" && mounted) {
          _toast(context, "扫描失败，已停止自动刮削");
        }
      }
    } catch (_) {
      // The settings page can still be used when an older server lacks this endpoint.
    } finally {
      _scanStatusRequestInFlight = false;
    }
  }

  Future<void> _checkActiveJob() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/scrape/jobs"),
        headers: widget.api.headers,
      );
      if (resp.statusCode == 200) {
        final jobs =
            (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
        final running = jobs.cast<Map<String, dynamic>?>().firstWhere(
              (j) => taskActive(j?['status']),
              orElse: () => null,
            );
        if (running != null && mounted) {
          setState(() {
            _scrapeJob = running;
            _scraping = true;
          });
          _pollJob(running["id"] as int);
        }
      }
    } catch (_) {}
  }

  Future<void> _startBatchScrape({String? afterScan}) async {
    setState(() => _scraping = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/scrape/batch"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "mode": "missing",
          if (afterScan != null) 'after_scan_id': afterScan,
        }),
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final jobId = data["job_id"] as int;
        final skipped = (data["skipped_locked"] as num?)?.toInt() ?? 0;
        if (mounted) {
          _toast(
            context,
            skipped > 0
                ? "扫描完成，已开始批量刮削（跳过 $skipped 个已锁定条目）"
                : "扫描完成，已开始批量刮削",
          );
        }
        if (mounted) _pollJob(jobId);
      } else {
        if (mounted) _toast(context, "刮削启动失败: ${_responseMessage(resp)}");
        if (mounted) setState(() => _scraping = false);
      }
    } catch (e) {
      if (mounted) _toast(context, "刮削启动失败: $e");
      if (mounted) setState(() => _scraping = false);
    }
  }

  Future<void> _pollJob(int jobId) async {
    if (_polledJobId == jobId) return;
    _polledJobId = jobId;
    while (mounted && _polledJobId == jobId) {
      await Future.delayed(const Duration(seconds: 2));
      if (!mounted) return;
      try {
        final resp = await http.get(
          Uri.parse("${widget.api.baseUrl}/api/scrape/jobs/$jobId"),
          headers: widget.api.headers,
        );
        if (resp.statusCode == 200) {
          final job = jsonDecode(resp.body) as Map<String, dynamic>;
          if (_polledJobId != jobId) return;
          if (mounted) setState(() => _scrapeJob = job);
          if (!taskActive(job['status'])) {
            _polledJobId = null;
            if (mounted) setState(() => _scraping = false);
            return;
          }
        }
      } catch (_) {}
    }
  }

  Widget _directorySection({
    required String title,
    required List<Map<String, dynamic>> items,
    required VoidCallback onAdd,
    required void Function(Map<String, dynamic> item) onEdit,
    required void Function(int id) onDelete,
    String? description,
    bool patchRoot = false,
  }) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionHeader(title, Icons.folder_outlined),
          if (description != null && description.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              description,
              style: AppText.bodySmall.copyWith(color: hintColor(context)),
            ),
          ],
          const SizedBox(height: 8),
          if (patchRoot ? _patchRootsPending : _rootsPending)
            PagePending(label: '正在读取$title')
          else if (items.isEmpty)
            _hintCard("\u6682\u65e0\u76ee\u5f55")
          else
            ...items.map(
              (r) => Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: cardBg(context),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: cardBorder(context)),
                ),
                child: Row(
                  children: [
                    Icon(
                      (r["source_type"] == "openlist")
                          ? Icons.cloud_outlined
                          : Icons.folder,
                      size: 20,
                      color: hintColor(context),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            (r["source_type"] == "openlist")
                                ? (patchRoot
                                    ? (r["analysis_mode"] == "auto"
                                        ? "OpenList 本地映射补丁库"
                                        : "OpenList 网盘补丁库")
                                    : "OpenList 游戏库")
                                : (patchRoot ? "服务端本地补丁库" : "\u672c\u5730\u6587\u4ef6\u6e90"),
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                          Text(
                            (r["source_path"] ?? r["path"] ?? "").toString(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 14),
                          ),
                          if (r.containsKey("analysis_mode"))
                            Text(
                              r["analysis_mode"] == "manual"
                                  ? "手动配置规则"
                                  : "自动分析压缩包",
                              style: AppText.bodySmall.copyWith(
                                color: hintColor(context),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      onPressed: _sourcesPending ? null : () => onEdit(r),
                      tooltip: "\u7f16\u8f91",
                    ),
                    IconButton(
                      icon: const Icon(
                        Icons.delete_outline,
                        color: Colors.red,
                        size: 20,
                      ),
                      onPressed: () => onDelete(r["id"] as int),
                      tooltip: "\u5220\u9664",
                    ),
                  ],
                ),
              ),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _sourcesPending || (patchRoot ? _patchRootsPending : _rootsPending) ? null : onAdd,
              icon: const Icon(Icons.add, size: 18),
              label: const Text("\u6dfb\u52a0\u76ee\u5f55"),
            ),
          ),
          const SizedBox(height: 24),
        ],
      );

  Widget _openListSourceSection() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sectionHeader("OpenList \u670d\u52a1\u5668", Icons.cloud_outlined),
          const SizedBox(height: 8),
          if (_sourcesPending)
            const PagePending(label: '正在读取 OpenList 文件源')
          else if (_fileSources.where((s) => s["type"] == "openlist").isEmpty)
            _hintCard("\u6682\u65e0 OpenList \u670d\u52a1\u5668")
          else
            ..._fileSources.where((s) => s["type"] == "openlist").map(
              (s) {
                final sourceId = s["id"] as int;
                final isTesting = _testingOpenListSources.contains(sourceId);
                return Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: cardBg(context),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: cardBorder(context)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.cloud_outlined,
                        size: 20,
                        color: hintColor(context),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              (s["name"] ?? "OpenList").toString(),
                              style: const TextStyle(fontSize: 14),
                            ),
                            Text(
                              (s["base_url"] ?? "").toString(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppText.bodySmall.copyWith(
                                color: hintColor(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.edit_outlined, size: 20),
                        onPressed: () => _saveOpenListSource(initial: s),
                        tooltip: "\u7f16\u8f91",
                      ),
                      IconButton(
                        icon: isTesting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(
                                Icons.wifi_tethering_outlined,
                                size: 20,
                              ),
                        onPressed: isTesting
                            ? null
                            : () => _testOpenListSource(sourceId),
                        tooltip: "测试连接",
                      ),
                    ],
                  ),
                );
              },
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _sourcesPending ? null : () => _saveOpenListSource(),
              icon: const Icon(Icons.add, size: 18),
              label: const Text("\u6dfb\u52a0 OpenList \u670d\u52a1\u5668"),
            ),
          ),
          const SizedBox(height: 24),
        ],
      );

  @override
  Widget build(BuildContext context) => AppScaffold(
        title: "扫描设置",
        subtitle: "配置游戏库、补丁库、OpenList 和刮削来源",
        leading: const Icon(Icons.manage_search_outlined, size: 24),
        scrollable: false,
        padding: EdgeInsets.zero,
        child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  _openListSourceSection(),
                  _directorySection(
                    title: "\u6e38\u620f\u5e93\u76ee\u5f55",
                    items: _roots,
                    onAdd: () => _addDirectory(patchRoot: false),
                    onEdit: (item) => _editDirectory(item, patchRoot: false),
                    onDelete: _delRoot,
                  ),
                  _directorySection(
                    title: "Steam \u8865\u4e01\u5e93\u76ee\u5f55",
                    items: _patchRoots,
                    description:
                        "添加补丁目录时选择“服务端本地补丁库”或“OpenList 补丁库”；OpenList 再选择本地映射或网盘，网盘模式不会下载远程压缩包探测目录树。",
                    onAdd: () => _addDirectory(patchRoot: true),
                    onEdit: (item) => _editDirectory(item, patchRoot: true),
                    onDelete: _delPatchRoot,
                    patchRoot: true,
                  ),
                  // ── Actions ──
                  _sectionHeader("操作", Icons.play_arrow_outlined),
                  const SizedBox(height: 8),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final narrow = constraints.maxWidth < 620;
                      final width = narrow
                          ? constraints.maxWidth
                          : (constraints.maxWidth - 12) / 2;
                      final scanActive = taskActive(_scanStatus?['status']);
                      final scrapeStatus = _scrapeJob?["status"]?.toString();
                      final scrapeActive = _scraping || taskActive(scrapeStatus);
                      final actionActive = _loading || scanActive || scrapeActive || _agentScanActive;
                      final pending = _rootsPending || _sourcesPending || _optionsPending || _scrapersPending;
                      final actionLabel = _agentScanActive ? "智能体扫描中..." : scanActive
                          ? "扫描中..."
                          : (scrapeActive ? "刮削中..." : _loading ? "正在读取…" : "扫描并刮削");
                      return Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        children: [
                          SizedBox(
                            width: width,
                            child: FilledButton.tonalIcon(
                              onPressed: !actionActive && !pending
                                  ? _scanAndScrapeNow
                                  : null,
                              icon: actionActive
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.sync, size: 18),
                              label: Text(actionLabel),
                              style: FilledButton.styleFrom(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                          SizedBox(
                            width: width,
                            child: OutlinedButton.icon(
                              onPressed: actionActive || pending ? null : _clearAndRescan,
                              icon: const Icon(Icons.delete_sweep, size: 18),
                              label: const Text("清空并重扫"),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.red,
                                side: const BorderSide(color: Colors.red),
                                padding:
                                    const EdgeInsets.symmetric(vertical: 14),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),

                  // ── Scan progress ──
                  const SizedBox(height: 20),
                  Row(children: [
                    Expanded(child: _sectionHeader("扫描进度", Icons.sync)),
                    TextButton.icon(
                      onPressed: () => Navigator.push(context, MaterialPageRoute(
                        builder: (_) => AgentJobsScreen(api: widget.api),
                      )),
                      icon: const Icon(Icons.history, size: 16),
                      label: const Text("智能体历史"),
                    ),
                  ]),
                  const SizedBox(height: 8),
                  AgentScanProgress(
                    key: ValueKey(_agentProgressRevision),
                    api: widget.api,
                    showCompleted: !taskActive(_scanStatus?['status']),
                    onActivityChanged: (active) {
                      if (mounted && active != _agentScanActive) {
                        setState(() => _agentScanActive = active);
                      }
                    },
                  ),
                  if (!_agentScanActive && _scanStatus != null &&
                      (taskActive(_scanStatus!['status']) || _scanStatus!['status']=='cancelled' ||
                          _scanStatus!["status"] == "completed" ||
                          _scanStatus!["status"] == "failed")) ...[
                    _buildScanStatusCard(),
                  ],

                  // ── Scrape job progress ──
                  if (_scrapeJob != null) ...[
                    const SizedBox(height: 20),
                    _sectionHeader("刮削进度", Icons.cloud_sync),
                    const SizedBox(height: 8),
                    _buildScrapeJobStatusCard(),
                  ],

                  const SizedBox(height: 24),

                  // ── Options ──
                  _sectionHeader("选项", Icons.tune),
                  const SizedBox(height: 8),
                  if (_optionsPending)
                    const PagePending(label: '正在读取扫描选项')
                  else
                  AppTileGroup(
                    child: Column(
                      children: [
                        ListTile(
                          title: const Text("游戏目录层级",
                              style: TextStyle(fontSize: 14)),
                          subtitle: Text(
                            _scanDepthLabel(_scanDepth),
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: "减少层级",
                                icon: const Icon(Icons.remove_circle_outline),
                                onPressed: _scanDepth <= 0
                                    ? null
                                    : () {
                                        setState(() => _scanDepth--);
                                        _saveScanSettings();
                                      },
                              ),
                              SizedBox(
                                width: 28,
                                child: Text(
                                  "$_scanDepth",
                                  textAlign: TextAlign.center,
                                  style: AppText.bodyMedium.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: "增加层级",
                                icon: const Icon(Icons.add_circle_outline),
                                onPressed: _scanDepth >= 8
                                    ? null
                                    : () {
                                        setState(() => _scanDepth++);
                                        _saveScanSettings();
                                      },
                              ),
                            ],
                          ),
                        ),
                        _divider(),
                        SwitchListTile(
                          title: const Text("自动扫描",
                              style: TextStyle(fontSize: 14)),
                          subtitle: Text(
                            _autoScan ? "每 $_interval 小时" : "关闭",
                            style: AppText.bodySmall.copyWith(
                              color: hintColor(context),
                            ),
                          ),
                          value: _autoScan,
                          onChanged: (v) {
                            setState(() => _autoScan = v);
                            _saveScanSettings();
                          },
                          dense: true,
                        ),
                        if (_autoScan) ...[
                          _divider(),
                          ListTile(
                            title: const Text(
                              "扫描间隔（小时）",
                              style: TextStyle(fontSize: 14),
                            ),
                            trailing: SizedBox(
                              width: 80,
                              child: TextField(
                                keyboardType: TextInputType.number,
                                decoration: InputDecoration(
                                  isDense: true,
                                  hintText: "$_interval",
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                                onChanged: (v) {
                                  final n = int.tryParse(v);
                                  if (n != null && n > 0)
                                    setState(() => _interval = n);
                                },
                                onSubmitted: (_) => _saveScanSettings(),
                                onEditingComplete: _saveScanSettings,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),

                  // ── Scraper sources ──
                  const SizedBox(height: 24),
                  _sectionHeader("刮削源", Icons.image_search),
                  const SizedBox(height: 8),
                  if (_scrapersPending)
                    const PagePending(label: '正在读取刮削源')
                  else ...[
                  _scraperModePicker(),
                  const SizedBox(height: 10),
                  if (_scraperMode == "nextmoe")
                    _nextmoeSourceCard()
                  else
                    _classicScraperList(),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: cardBg(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: cardBorder(context)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "HTTP 代理",
                          style: AppText.bodySmall.copyWith(
                            fontWeight: FontWeight.w600,
                            color: subTextColor(context),
                          ),
                        ),
                        Text(
                          "刮削源通过代理访问，如日本代理",
                          style:
                              AppText.label.copyWith(color: Colors.grey[600]),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _keys["proxy"],
                                decoration: InputDecoration(
                                  hintText: "http://127.0.0.1:7890",
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              onPressed: _testProxy,
                              child: const Text("测试"),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 12,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: FilledButton.icon(
                            onPressed: _saveProxy,
                            icon: const Icon(Icons.save_outlined, size: 17),
                            label: const Text("保存代理"),
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  ],
                ],
              ),
      );

  Widget _hikarinagiCredentialSettings() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "Hikarinagi 凭据",
            style: AppText.bodySmall.copyWith(
              fontWeight: FontWeight.w600,
              color: subTextColor(context),
            ),
          ),
          Text(
            "使用 Client ID / Secret 获取 catalog API token，密钥保存在服务端配置中",
            style: AppText.label.copyWith(color: Colors.grey[600]),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["hikarinagi_client_id"],
            decoration: InputDecoration(
              labelText: "Client ID",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["hikarinagi_client_secret"],
            obscureText: true,
            decoration: InputDecoration(
              labelText: "Client Secret",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            value: _hikarinagiScopes.contains(_keys["hikarinagi_scope"]!.text)
                ? _keys["hikarinagi_scope"]!.text
                : "catalog:full",
            decoration: InputDecoration(
              labelText: "Scope",
              helperText: "catalog:full 包含 NSFW 与乙女向条目",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
            items: _hikarinagiScopes
                .map(
                  (scope) => DropdownMenuItem<String>(
                    value: scope,
                    child: Text(scope),
                  ),
                )
                .toList(),
            onChanged: (value) {
              if (value != null) {
                setState(() => _keys["hikarinagi_scope"]!.text = value);
                _scheduleScraperSave(immediate: true);
              }
            },
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _testingHikarinagi ? null : _testHikarinagi,
              icon: _testingHikarinagi
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_tethering_outlined, size: 17),
              label: const Text("测试连接"),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(String title, IconData icon) => Row(
        children: [
          Icon(icon, size: 18, color: sectionIconColor(context)),
          const SizedBox(width: 6),
          Text(
            title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: sectionTextColor(context),
            ),
          ),
        ],
      );

  Widget _hintCard(String text) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: cardBg(context),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: cardBorder(context)),
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: hintColor(context)),
            const SizedBox(width: 8),
            Text(
              text,
              style: AppText.bodyMedium.copyWith(color: hintColor(context)),
            ),
          ],
        ),
      );

  Widget _divider() =>
      Divider(height: 1, thickness: 0.5, color: cardBorder(context));

  Widget _jobStatusIcon(Object? status) {
    switch (status?.toString()) {
      case "running":
        return Icon(Icons.sync, size: 24, color: Colors.blue[300]);
      case "completed":
        return Icon(Icons.check_circle, size: 24, color: Colors.green[300]);
      case "failed":
        return Icon(Icons.error, size: 24, color: Colors.red[300]);
      default:
        return Icon(Icons.schedule, size: 24, color: subTextColor(context));
    }
  }

  Future<void> _confirmEmptyRoot(int root, String run) async {
    final scope = widget.api.sessionScope;
    final ok = await confirmDestructiveAction(context, section: '游戏库　/　扫描',
        title: '游戏目录 #$root 确实已搬空？', action: '确认已搬空',
        message: '如果是挂载掉线，请取消并恢复挂载。确认后会重新检查该目录，只将确实消失的扫描条目标为已移除，不删除文件。');
    if (!mounted || ok != true || scope != widget.api.sessionScope) return;
    try {
      final uri = Uri.parse('${widget.api.baseUrl}/api/roots/$root/refresh')
          .replace(queryParameters: {'confirm_empty': 'true', 'after_run': run});
      final resp = await http.post(uri, headers: widget.api.headers);
      if (!mounted || scope != widget.api.sessionScope) return;
      if (resp.statusCode != 200) throw Exception(_responseMessage(resp));
      await _loadScanStatus();
    } catch (e) {
      if (mounted) await showFeedbackDialog(context, '$e', error: true);
    }
  }

  Widget _buildScanStatusCard() {
    final status = _scanStatus!["status"]?.toString() ?? "idle";
    final total = (_scanStatus!["roots_total"] as num?)?.toInt() ?? 0;
    final completed = (_scanStatus!["roots_completed"] as num?)?.toInt() ?? 0;
    final progress = total > 0
        ? (completed / total).clamp(0.0, 1.0).toDouble()
        : null;
    final isActive = taskActive(status);
    final id = _scanStatus!['run_id'];
    final control = id is String ? TaskControl(widget.api,'/api/roots/scan-status','/api/roots/scan-status/$id/stop',id,idField:'run_id') : null;
    final title = switch (status) {
      "pending" => "常规扫描排队中...",
      "running" => "常规扫描中...",
      'stopping' => '正在停止…',
      'cancelled' => '常规扫描已停止',
      "completed" => "常规扫描完成",
      "failed" => "常规扫描失败",
      _ => "扫描状态未知",
    };

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: TaskProgressCardBody(
          actions: [if(control!=null) ...[
            TextButton(onPressed:()=>showTaskDetails(context,'常规游戏库扫描',control,_scanStatus!),child:const Text('查看详情')),
            if (status == 'failed' && id is String)
              for (final root in (_scanStatus!['empty_roots'] as List? ?? []).whereType<int>())
                TextButton(onPressed: () => _confirmEmptyRoot(root, id), child: Text('确认目录 #$root 已搬空')),
            if(isActive) TaskStopButton(key:ValueKey(id),control:control,status:status,onChanged:(next){setState((){_scrapeAfterScan=false;_scanStatus=next;});}),
          ]],header:Row(
            children: [
              Icon(
                isActive
                    ? Icons.sync
                    : (status == "failed" ? Icons.error : Icons.check_circle),
                size: 24,
                color: isActive
                    ? Colors.blue[300]
                    : (status == "failed" ? Colors.red[300] : Colors.green[300]),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: AppText.body.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          progress:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[if (_scanStatus!["current_root"] != null) ...[
            const SizedBox(height: 4),
            Text(
              "正在处理: ${_scanStatus!["current_root"]}",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          if (_scanStatus!["message"] != null && !isActive) ...[
            const SizedBox(height: 4),
            Text(
              _scanStatus!["message"].toString(),
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          if (progress != null && isActive) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: cardBorder(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              "$completed / $total 个目录",
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
        ]),
      ),
    );
  }

  int _jobInt(String key, [String? fallbackKey]) {
    final value = _scrapeJob?[key] ??
        (fallbackKey == null ? null : _scrapeJob?[fallbackKey]);
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? "") ?? 0;
  }

  String? _jobText(String key) {
    final value = _scrapeJob?[key];
    final text = value?.toString().trim() ?? "";
    return text.isEmpty ? null : text;
  }

  String _scrapeStageLabel(String? stage) => switch (stage) {
        "queued" => "排队中",
        "started" => "已开始",
        "game" => "准备处理游戏",
        "reuse_metadata" => "复用已有元数据",
        "reused" => "已复用已有元数据",
        "search" => "搜索元数据",
        "matched" => "已匹配结果",
        "search_timeout" => "搜索超时",
        "search_failed" => "搜索失败",
        "download_cover" => "下载封面",
        "download_hero" => "下载背景图",
        "apply_metadata" => "写入元数据",
        "completed_game" => "单个游戏完成",
        "game_timeout" => "单个游戏超时",
        "game_failed" => "单个游戏失败",
        "completed" => "任务完成",
        "cancelled" => "已取消",
        "interrupted" => "服务重启中断",
        "stale" => "心跳超时",
        "failed" => "任务失败",
        null => "未知阶段",
        _ => stage,
      };

  String _scrapeSourceLabel(String? source) {
    if (source == null) return "";
    if (source == "metadata_cache") return "已有元数据";
    return _scraperLabels[source] ?? source;
  }

  String _formatScrapeTime(String? raw) {
    if (raw == null || raw.isEmpty) return "";
    try {
      final value = DateTime.parse(raw).toLocal();
      String two(int input) => input.toString().padLeft(2, "0");
      return "${two(value.hour)}:${two(value.minute)}:${two(value.second)}";
    } catch (_) {
      return raw;
    }
  }

  Widget _scrapeMetaChip(String label, String value) => Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cardBorder(context).withValues(alpha: 0.28),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          "$label: $value",
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppText.label.copyWith(color: subTextColor(context)),
        ),
      );

  Widget _buildScrapeJobStatusCard() {
    final job = _scrapeJob;
    if (job == null) return const SizedBox.shrink();
    final status = _jobText("status") ?? "unknown";
    final total = _jobInt("total_games");
    final processed = _jobInt("processed_games", "completed_games");
    final successful = _jobInt("successful_games");
    final failed = _jobInt("failed_games");
    final currentGame = _jobText("current_game");
    final currentGameId = _jobInt("current_game_id");
    final currentSource = _scrapeSourceLabel(_jobText("current_source"));
    final currentQuery = _jobText("current_query");
    final currentStage = _scrapeStageLabel(_jobText("current_stage"));
    final lastError = _jobText("last_error");
    final heartbeat = _formatScrapeTime(_jobText("heartbeat_at"));
    final progress =
        total > 0 ? (processed / total).clamp(0.0, 1.0).toDouble() : null;
    final active = taskActive(status);
    final id=job['id'] as int;
    final control=TaskControl(widget.api,'/api/scrape/jobs/$id','/api/scrape/jobs/$id/cancel',id);
    final chips = <Widget>[];
    if (currentSource.isNotEmpty) {
      chips.add(_scrapeMetaChip("来源", currentSource));
    }
    chips.add(_scrapeMetaChip("阶段", currentStage));
    if (currentQuery != null) chips.add(_scrapeMetaChip("查询", currentQuery));
    if (heartbeat.isNotEmpty) chips.add(_scrapeMetaChip("心跳", heartbeat));

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: TaskProgressCardBody(
          actions:[TextButton(onPressed:()=>showTaskDetails(context, '刮削任务',control,job),child:const Text('查看详情')),
            if(active) TaskStopButton(key:ValueKey(id),control:control,status:status,onChanged:(next)=>setState(()=>_scrapeJob={...job,...next})),
          ],header:Row(
            children: [
              _jobStatusIcon(status),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _jobStatusLabel(status),
                      style: AppText.body.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (currentGame != null)
                      Text(
                        currentGameId > 0
                            ? "正在处理: #$currentGameId $currentGame"
                            : "正在处理: $currentGame",
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.label.copyWith(color: hintColor(context)),
                      ),
                  ],
                ),
              ),
            ],
          ),
          progress:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[if (progress != null) ...[
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 6,
                backgroundColor: cardBorder(context),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  "$processed / $total 已处理",
                  style: AppText.label.copyWith(color: hintColor(context)),
                ),
                if (successful > 0)
                  Text(
                    "成功: $successful",
                    style: AppText.label.copyWith(color: Colors.green[300]),
                  ),
                if (failed > 0)
                  Text(
                    "失败: $failed",
                    style: AppText.label.copyWith(color: Colors.red[300]),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: chips),
          if (lastError != null) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.red.withValues(alpha: 0.25)),
              ),
              child: Text(
                lastError,
                style: AppText.label.copyWith(color: Colors.red[300]),
              ),
            ),
          ],
          if (status == "completed") _buildCompletedSummary(),
        ]),
      ),
    );
  }

  Widget _buildCompletedSummary() {
    final failed = _jobInt("failed_games");
    final successful = _jobInt("successful_games");
    final total = _jobInt("total_games");
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Icon(Icons.check_circle, size: 16, color: Colors.green[300]),
          const SizedBox(width: 6),
          Text(
            "${successful > 0 ? successful : total - failed} 成功, $failed 失败",
            style: AppText.label.copyWith(color: subTextColor(context)),
          ),
        ],
      ),
    );
  }

  String _jobStatusLabel(Object? status) {
    switch (status?.toString()) {
      case "pending":
        return "等待开始...";
      case "running":
        return "正在刮削...";
      case "completed":
        return "刮削完成";
      case 'stopping':
        return '正在停止…';
      case 'cancelled':
        return '刮削已停止';
      case "failed":
        return "刮削失败";
      default:
        return status?.toString() ?? "未知";
    }
  }

  // ── Scraper settings ──

  Future<void> _loadScraperSettings() async {
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/settings/scraper"),
        headers: widget.api.headers,
      );
      if (!mounted) return;
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        for (final k in _keys.keys) {
          _keys[k]?.text = data[k]?.toString() ?? "";
        }
        final serverOrder = data["scraper_order"];
        if (serverOrder is List) {
          _scraperOrder = _normalizeScraperOrder(serverOrder);
        }
        final enabled = data["enabled_scrapers"];
        if (enabled is List) {
          final enabledSet = enabled.map((value) => value.toString()).toSet();
          for (final source in _sources.keys) {
            _sources[source] = enabledSet.contains(source);
          }
          _scraperMode =
              enabledSet.contains("nextmoe") ? "nextmoe" : "classic";
        }
        final nameSource = data["nextmoe_patch_name_source"];
        if (nameSource is String && nameSource.isNotEmpty) {
          _patchNameSource = nameSource == "steam" ? "steam" : "nextmoe";
        }
      }
    } catch (_) {}
  }

  Timer? _scraperSaveTimer;
  bool _scraperSaveInFlight = false;
  bool _scraperSaveQueued = false;

  /// Auto-save entry point: immediate for discrete actions (toggles, mode,
  /// ordering), debounced for text fields so typing does not spam the server.
  void _scheduleScraperSave({bool immediate = false}) {
    _scraperSaveTimer?.cancel();
    if (immediate) {
      unawaited(_flushScraperSave());
      return;
    }
    _scraperSaveTimer = Timer(
      const Duration(milliseconds: 800),
      () => unawaited(_flushScraperSave()),
    );
  }

  Future<void> _flushScraperSave() async {
    if (_scraperSaveInFlight) {
      _scraperSaveQueued = true;
      return;
    }
    _scraperSaveInFlight = true;
    try {
      await _saveScraperConfig();
    } finally {
      _scraperSaveInFlight = false;
      if (_scraperSaveQueued && mounted) {
        _scraperSaveQueued = false;
        await _flushScraperSave();
      }
    }
  }

  /// The proxy is saved explicitly: it takes effect for every scraper, so a
  /// half-typed value must not be pushed by the auto-save debounce.
  Future<void> _saveProxy() async {
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/settings/scraper"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({"proxy": _keys["proxy"]!.text.trim()}),
      );
      if (!mounted) return;
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        _toast(context, "代理已保存");
      } else {
        _toast(context, "代理保存失败: ${resp.statusCode}");
      }
    } catch (e) {
      if (mounted) _toast(context, "代理保存失败: $e");
    }
  }

  Future<bool> _saveScraperConfig({bool showSuccessToast = false}) async {
    final body = <String, dynamic>{};
    for (final k in _keys.keys) {
      body[k] = _keys[k]!.text.trim();
    }
    body["scraper_order"] = _scraperOrder;
    body["nextmoe_patch_name_source"] = _patchNameSource;
    body["enabled_scrapers"] = _scraperMode == "nextmoe"
        ? <String>["nextmoe"]
        : _classicScraperOrder
            .where((source) => _sources[source] ?? false)
            .toList();
    final http.Response resp;
    try {
      resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/settings/scraper"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode(body),
      );
    } catch (e) {
      if (mounted) _toast(context, "刮削源配置保存失败: $e");
      return false;
    }
    if (!mounted) return false;
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      if (showSuccessToast) _toast(context, "刮削源配置已保存");
      return true;
    }
    _toast(context, "刮削源配置保存失败: ${resp.statusCode}");
    return false;
  }

  Widget _nextmoeCredentialSettings() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cardBorder(context)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "NextMoe 凭据",
            style: AppText.bodySmall.copyWith(
              fontWeight: FontWeight.w600,
              color: subTextColor(context),
            ),
          ),
          Text(
            "在 developer.nextmoe.dev 自助创建应用并勾选 catalog:read，密钥保存在服务端配置中",
            style: AppText.label.copyWith(color: Colors.grey[600]),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _keys["nextmoe_api_key"],
            obscureText: true,
            onChanged: (_) => _scheduleScraperSave(),
            onEditingComplete: () => _scheduleScraperSave(immediate: true),
            decoration: InputDecoration(
              labelText: "API Key",
              hintText: "nmk_live_...",
              isDense: true,
              border:
                  OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _testingNextMoe ? null : _testNextMoe,
              icon: _testingNextMoe
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi_tethering_outlined, size: 17),
              label: const Text("测试连接"),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _testNextMoe() async {
    setState(() => _testingNextMoe = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/nextmoe-test"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "api_key": _keys["nextmoe_api_key"]!.text.trim(),
        }),
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted) {
        _toast(
          context,
          data["ok"] == true
              ? "NextMoe 连接正常（${data["latency_ms"]}ms）"
              : "NextMoe 连接失败: ${data["error"]}",
        );
      }
    } catch (e) {
      if (mounted) _toast(context, "NextMoe 连接失败: $e");
    } finally {
      if (mounted) setState(() => _testingNextMoe = false);
    }
  }

  Future<void> _testHikarinagi() async {
    setState(() => _testingHikarinagi = true);
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/hikarinagi-test"),
        headers: {"Content-Type": "application/json", ...widget.api.headers},
        body: jsonEncode({
          "client_id": _keys["hikarinagi_client_id"]!.text.trim(),
          "client_secret": _keys["hikarinagi_client_secret"]!.text.trim(),
          "scope": _keys["hikarinagi_scope"]!.text.trim().isEmpty
              ? "catalog:full"
              : _keys["hikarinagi_scope"]!.text.trim(),
        }),
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted) {
        _toast(
          context,
          data["ok"] == true
              ? "Hikarinagi 连接正常（${data["latency_ms"]}ms）"
              : "Hikarinagi 连接失败: ${data["error"]}",
        );
      }
    } catch (e) {
      if (mounted) _toast(context, "Hikarinagi 连接失败: $e");
    } finally {
      if (mounted) setState(() => _testingHikarinagi = false);
    }
  }

  Future<void> _testProxy() async {
    try {
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/settings/proxy-test"),
        headers: widget.api.headers,
      );
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      if (mounted)
        _toast(
          context,
          data["ok"] == true
              ? "连接成功: ${data["latency_ms"]}ms"
              : "连接失败: ${data["error"]}",
        );
    } catch (e) {
      if (mounted) _toast(context, "$e");
    }
  }

  List<String> _normalizeScraperOrder(Iterable values) {
    final result = <String>[];
    for (final value in values) {
      final source = value.toString();
      if (_scraperLabels.containsKey(source) && !result.contains(source)) {
        result.add(source);
      }
    }
    for (final source in _defaultScraperOrder) {
      if (!result.contains(source)) result.add(source);
    }
    return result;
  }

  Widget _classicScraperList() {
    final sources = _classicScraperOrder;
    return ReorderableListView.builder(
      shrinkWrap: true,
      buildDefaultDragHandles: false,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: sources.length,
      onReorderItem: _reorderClassicSources,
      itemBuilder: (context, index) {
        final source = sources[index];
        final hasCreds = source == "hikarinagi";
        final card = _srcCard(
          key: ValueKey("$source-card"),
          index: index,
          label: _scraperLabels[source]!,
          src: source,
          credToggle: hasCreds,
          credsOpen: hasCreds && _hikarinagiCredsOpen,
          onToggleCreds: hasCreds
              ? () =>
                  setState(() => _hikarinagiCredsOpen = !_hikarinagiCredsOpen)
              : null,
        );
        if (!hasCreds) return card;
        // ReorderableListView needs the key on the widget it is handed, so the
        // row plus its inline credentials travel as one keyed block.
        return Column(
          key: ValueKey("$source-block"),
          mainAxisSize: MainAxisSize.min,
          children: [
            card,
            if (_hikarinagiCredsOpen) _hikarinagiCredentialSettings(),
          ],
        );
      },
    );
  }

  Widget _patchNameSourceCard() {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: AppTileGroup(
        child: SwitchListTile(
          title: const Text("补丁名称用 Steam 名称", style: TextStyle(fontSize: 14)),
          subtitle: Text(
            "开启：先刮出 AppID，再用 Steam 商店名称；关闭：直接用 NextMoe 名称",
            style: AppText.bodySmall.copyWith(color: hintColor(context)),
          ),
          value: _patchNameSource == "steam",
          onChanged: (value) {
            setState(() => _patchNameSource = value ? "steam" : "nextmoe");
            _scheduleScraperSave(immediate: true);
          },
          dense: true,
        ),
      ),
    );
  }

  Widget _nextmoeSourceCard() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _srcCard(
          key: const ValueKey("nextmoe"),
          index: 0,
          label: _scraperLabels["nextmoe"]!,
          src: "nextmoe",
          draggable: false,
          showSwitch: false,
          credToggle: true,
          credsOpen: _nextmoeCredsOpen,
          onToggleCreds: () =>
              setState(() => _nextmoeCredsOpen = !_nextmoeCredsOpen),
        ),
        if (_nextmoeCredsOpen) ...[
          _patchNameSourceCard(),
          _nextmoeCredentialSettings(),
        ],
      ],
    );
  }

  String _scraperMode = "classic";
  String _patchNameSource = "nextmoe";
  bool _hikarinagiCredsOpen = false;
  bool _nextmoeCredsOpen = false;

  List<String> get _classicScraperSources =>
      _defaultScraperOrder.where((source) => source != "nextmoe").toList();

  List<String> get _classicScraperOrder =>
      _scraperOrder.where((source) => source != "nextmoe").toList();

  void _reorderClassicSources(int oldIndex, int newIndex) {
    setState(() {
      final sources = _classicScraperOrder;
      final moved = sources.removeAt(oldIndex);
      sources.insert(newIndex, moved);
      _scraperOrder = [...sources, "nextmoe"];
    });
    _scheduleScraperSave(immediate: true);
  }

  static const _modeSlideDuration = Duration(milliseconds: 380);

  Widget _scraperModePicker() {
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = AppGap.sm;
        final total = (constraints.maxWidth - gap).clamp(0.0, double.infinity);
        // Narrow screens get a gentler split so both labels stay readable.
        final selectedFraction = constraints.maxWidth < 360 ? 0.62 : 0.7;
        final selectorWidth = total * selectedFraction;
        final otherWidth = total - selectorWidth;
        final classicWidth =
            _scraperMode == "classic" ? selectorWidth : otherWidth;
        final nextmoeWidth = total - classicWidth;
        return Row(
          children: [
            AnimatedContainer(
              duration: _modeSlideDuration,
              curve: Curves.easeInOutCubic,
              width: classicWidth,
              child: _scraperModeCard("classic", "普通模式"),
            ),
            const SizedBox(width: gap),
            AnimatedContainer(
              duration: _modeSlideDuration,
              curve: Curves.easeInOutCubic,
              width: nextmoeWidth,
              child: _scraperModeCard("nextmoe", "NextMoe 模式"),
            ),
          ],
        );
      },
    );
  }

  Widget _scraperModeCard(String mode, String label) {
    final selected = _scraperMode == mode;
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        setState(() => _scraperMode = mode);
        _scheduleScraperSave(immediate: true);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color:
              selected ? cs.primary.withValues(alpha: 0.12) : cardBg(context),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? cs.primary.withValues(alpha: 0.55)
                : cardBorder(context),
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 18,
              color: selected ? cs.primary : hintColor(context),
            ),
            const SizedBox(width: AppGap.sm),
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  label,
                  maxLines: 1,
                  style: AppText.bodySmall.copyWith(
                    fontWeight: FontWeight.w700,
                    color: selected ? cs.primary : subTextColor(context),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _scraperSourceIcon(String source) {
    final asset = sourceIconAsset(source);
    if (asset != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: Image.asset(asset, width: 22, height: 22, fit: BoxFit.cover),
      );
    }
    return Icon(
      source == "vndb_kana"
          ? Icons.menu_book_rounded
          : Icons.public_rounded,
      size: 22,
      color: source == "vndb_kana" ? Colors.indigo : hintColor(context),
    );
  }

  Widget _srcCard({
    required Key key,
    required int index,
    required String label,
    required String src,
    bool draggable = true,
    bool showSwitch = true,
    bool credToggle = false,
    bool credsOpen = false,
    VoidCallback? onToggleCreds,
  }) {
    final enabled = _sources[src] ?? false;
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: key,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 2, 6, 2),
      decoration: BoxDecoration(
        color: cardBg(context),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color:
              enabled ? cs.primary.withValues(alpha: 0.28) : cardBorder(context),
        ),
      ),
      child: Row(
        children: [
          if (draggable)
            ReorderableDragStartListener(
              index: index,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  Icons.drag_handle,
                  color: hintColor(context),
                  size: 20,
                ),
              ),
            )
          else
            const SizedBox(width: 8),
          const SizedBox(width: 4),
          _scraperSourceIcon(src),
          const SizedBox(width: AppGap.md),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14),
            ),
          ),
          if (credToggle)
            IconButton(
              tooltip: credsOpen ? "收起凭据" : "填写凭据",
              visualDensity: VisualDensity.compact,
              color: credsOpen ? cs.primary : hintColor(context),
              icon: AnimatedRotation(
                turns: credsOpen ? 0.5 : 0,
                duration: const Duration(milliseconds: 180),
                child: const Icon(Icons.expand_more_rounded, size: 20),
              ),
              onPressed: onToggleCreds,
            ),
          if (showSwitch)
            Switch(
              value: enabled,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (v) {
                setState(() => _sources[src] = v);
                _scheduleScraperSave(immediate: true);
              },
            )
          else
            const SizedBox(width: 10),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _scraperSaveTimer?.cancel();
    _scanStatusTimer?.cancel();
    for (final c in _keys.values) {
      c.dispose();
    }
    super.dispose();
  }
}

// ── Display Sub-Page ──
class _WindowBehaviorPage extends StatefulWidget {
  const _WindowBehaviorPage();
  @override
  State<_WindowBehaviorPage> createState() => _WindowBehaviorPageState();
}

class _WindowBehaviorPageState extends State<_WindowBehaviorPage> {
  bool _trayEnabled = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted)
      setState(() {
        _trayEnabled = prefs.getBool("minimize_to_tray") ?? false;
      });
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: "窗口行为",
      subtitle: "桌面客户端的窗口与托盘行为",
      leading: const Icon(Icons.window_outlined, size: 24),
      scrollable: false,
      padding: EdgeInsets.zero,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _sectionTitle("窗口行为"),
          const SizedBox(height: 8),
          AppTileGroup(
            radius: 14,
            child: SwitchListTile(
              secondary: const Icon(Icons.window_outlined),
              title: const Text("关闭时最小化到托盘", style: TextStyle(fontSize: 14)),
              subtitle: Text(
                _trayEnabled ? "点击关闭按钮时隐藏到系统托盘" : "点击关闭按钮直接退出",
                style: AppText.label.copyWith(color: hintColor(context)),
              ),
              value: _trayEnabled,
              onChanged: (v) async {
                setState(() => _trayEnabled = v);
                await SharedPreferences.getInstance().then(
                  (p) => p.setBool("minimize_to_tray", v),
                );
              },
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
        child: Row(
          children: [
            Container(
              width: 3,
              height: 16,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              t,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: sectionTextColor(context),
              ),
            ),
          ],
        ),
      );
}

// ── User Management Sub-Page ──
class _UserManagePage extends StatefulWidget {
  final ApiClient api;
  const _UserManagePage({required this.api});
  @override
  State<_UserManagePage> createState() => _UserManagePageState();
}

class _UserManagePageState extends State<_UserManagePage> {
  List<Map<String, dynamic>> _users = [];
  String? _usersError;
  bool _loading = true;
  int _currentUserId = 0;
  String _currentRole = "user";

  Future<Map<String, String>> get _authHeaders async {
    final origin = widget.api.baseUrl;
    await ApiClient.restoreToken();
    final token = tokenForServer(origin) ?? "";
    final headers = {"Content-Type": "application/json"};
    if (token.isNotEmpty) {
      headers["Authorization"] = "Bearer $token";
    }
    return headers;
  }

  @override
  void initState() {
    super.initState();
    _loadCurrentUser();
    _loadUsers();
  }

  Future<void> _loadCurrentUser() async {
    final prefs = await SharedPreferences.getInstance();
    _currentRole = prefs.getString("role") ?? "user";
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/auth/profile/me"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        if (mounted)
          setState(() {
            _currentUserId = data["id"] ?? 0;
            _currentRole = data["role"]?.toString() ?? _currentRole;
          });
      }
    } catch (_) {}
  }

  Future<void> _loadUsers() async {
    if (mounted)
      setState(() {
        _loading = true;
        _usersError = null;
      });
    try {
      final resp = await http.get(
        Uri.parse("${widget.api.baseUrl}/api/auth/users"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        if (mounted)
          setState(() {
            _users =
                (jsonDecode(resp.body) as List).cast<Map<String, dynamic>>();
          });
      } else if (mounted) {
        setState(() {
          _users = [];
          _usersError = resp.statusCode == 401
              ? "登录已失效，请重新登录"
              : "加载失败（HTTP ${resp.statusCode}）";
        });
      }
    } catch (e) {
      if (mounted)
        setState(() {
          _users = [];
          _usersError = "加载失败: $e";
        });
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _setRole(Map<String, dynamic> u, String newRole) async {
    String actionLabel;
    String confirmMsg;
    switch (newRole) {
      case "admin":
        actionLabel = "设为管理员";
        confirmMsg = "确定将「${u["username"]}」设为管理员吗？";
        break;
      default:
        actionLabel = "取消管理员";
        confirmMsg = "确定取消「${u["username"]}」的管理员权限吗？";
    }
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(actionLabel),
        content: Text(confirmMsg),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text("取消")),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(actionLabel)),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/${u["id"]}"),
        headers: await _authHeaders,
        body: jsonEncode({"role": newRole}),
      );
      if (resp.statusCode == 200) {
        await _loadCurrentUser();
        _loadUsers();
        if (mounted) _toast(context, "$actionLabel 成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "操作失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "操作失败");
    }
  }

  Future<void> _editUser(Map<String, dynamic> u) async {
    final bindings = (u["oauth_bindings"] as List? ?? []).whereType<Map>();
    final hikarinagi =
        bindings.where((b) => b["provider"] == "hikarinagi").firstOrNull;
    final originalHikarinagiId = hikarinagi?["user_id"];
    final hikarinagiIdCtrl =
        TextEditingController(text: originalHikarinagiId?.toString() ?? "");
    var clearHikarinagi = false;
    final nameCtrl = TextEditingController(text: u["username"] ?? "");
    final passCtrl = TextEditingController();
    final nextmoeIdCtrl = TextEditingController(
      text: u["oauth_user_id"]?.toString() ?? "",
    );
    final result = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("编辑用户"),
        content: SingleChildScrollView(
            child: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                          labelText: "用户名", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: passCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                          labelText: "新密码（留空不修改）", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: nextmoeIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "NextMoe 用户 ID",
                        helperText: "留空则解除现有绑定；修改后需重新登录完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: hikarinagiIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: "Hikarinagi 用户 ID（可选）",
                        helperText: hikarinagi?["bound"] == true &&
                                originalHikarinagiId == null
                            ? "已绑定，重新授权后补全 ID；留空保留现有绑定"
                            : "修改后需重新授权；留空保留现有绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    if (hikarinagi != null)
                      StatefulBuilder(
                          builder: (context, update) => CheckboxListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text("解除 Hikarinagi 绑定"),
                                value: clearHikarinagi,
                                onChanged: (value) => update(
                                    () => clearHikarinagi = value == true),
                              )),
                  ],
                ))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
          FilledButton(
            onPressed: () {
              if (nameCtrl.text.trim().isEmpty) return;
              final id = hikarinagiIdCtrl.text.trim();
              if (!clearHikarinagi &&
                  id.isNotEmpty &&
                  (int.tryParse(id) == null || int.parse(id) <= 0)) {
                _toast(context, "Hikarinagi 用户 ID 必须是正整数");
                return;
              }
              Navigator.pop(ctx, true);
            },
            child: const Text("保存"),
          ),
        ],
      ),
    );
    if (result != true) return;
    try {
      final body = <String, dynamic>{"username": nameCtrl.text.trim()};
      if (clearHikarinagi) {
        body["clear_hikarinagi"] = true;
      } else if (hikarinagiIdCtrl.text.trim().isNotEmpty &&
          hikarinagiIdCtrl.text.trim() != originalHikarinagiId?.toString()) {
        body["hikarinagi_user_id"] = int.parse(hikarinagiIdCtrl.text.trim());
      }
      if (passCtrl.text.isNotEmpty) body["password"] = passCtrl.text;
      final originalId = u["oauth_user_id"];
      final nextmoeId = int.tryParse(nextmoeIdCtrl.text.trim());
      if (nextmoeId != null && nextmoeId > 0) {
        if (nextmoeId != originalId) body["nextmoe_user_id"] = nextmoeId;
      } else if (originalId != null) {
        body["clear_nextmoe"] = true;
      }
      final resp = await http.put(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/${u["id"]}"),
        headers: await _authHeaders,
        body: jsonEncode(body),
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "更新成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "更新失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "更新失败");
    }
  }

  Future<void> _deleteUser(int userId, String username) async {
    final confirmed = await confirmDestructiveAction(context, section: '设置　/　用户管理', title: '删除用户？', item: username, message: '此用户将无法再登录。此操作不可撤销。', action: '删除用户');
    if (confirmed != true) return;
    try {
      final resp = await http.delete(
        Uri.parse("${widget.api.baseUrl}/api/auth/users/$userId"),
        headers: await _authHeaders,
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "已删除");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "删除失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "删除失败");
    }
  }

  Future<void> _createUser() async {
    final nameCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final nextmoeIdCtrl = TextEditingController();
    final hikarinagiIdCtrl = TextEditingController();
    final result = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("创建用户"),
        content: SingleChildScrollView(
            child: SizedBox(
                width: 420,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(
                          labelText: "用户名", isDense: true),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: passCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: "密码（可留空）",
                        helperText: "至少设置密码，或填写一种第三方账号 ID",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: nextmoeIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "NextMoe 用户 ID（可选）",
                        helperText: "填写后该用户首次 NextMoe 登录会自动完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: hikarinagiIdCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: "Hikarinagi 用户 ID（可选）",
                        helperText: "填写后该用户首次 Hikarinagi 登录会自动完成绑定",
                        helperMaxLines: 3,
                        isDense: true,
                      ),
                    ),
                  ],
                ))),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text("取消")),
          FilledButton(
            onPressed: () {
              if (nameCtrl.text.trim().isEmpty) return;
              final password = passCtrl.text;
              if (password.isNotEmpty && password.length < 4) return;
              final nextmoeId = nextmoeIdCtrl.text.trim();
              final hikarinagiId = hikarinagiIdCtrl.text.trim();
              if (password.isEmpty &&
                  nextmoeId.isEmpty &&
                  hikarinagiId.isEmpty) {
                _toast(context, "请设置密码或填写一种第三方账号 ID");
                return;
              }
              if ([nextmoeId, hikarinagiId].any((id) =>
                  id.isNotEmpty &&
                  (int.tryParse(id) == null || int.parse(id) <= 0))) {
                _toast(context, "第三方用户 ID 必须是正整数");
                return;
              }
              Navigator.pop(ctx, true);
            },
            child: const Text("创建"),
          ),
        ],
      ),
    );
    if (result != true) return;
    try {
      final body = <String, dynamic>{
        "username": nameCtrl.text.trim(),
        "role": "user",
      };
      if (passCtrl.text.isNotEmpty) body["password"] = passCtrl.text;
      final nextmoeId = int.tryParse(nextmoeIdCtrl.text.trim());
      final hikarinagiId = int.tryParse(hikarinagiIdCtrl.text.trim());
      if (hikarinagiId != null) body["hikarinagi_user_id"] = hikarinagiId;
      if (nextmoeId != null && nextmoeId > 0) {
        body["nextmoe_user_id"] = nextmoeId;
      }
      final resp = await http.post(
        Uri.parse("${widget.api.baseUrl}/api/auth/users"),
        headers: await _authHeaders,
        body: jsonEncode(body),
      );
      if (resp.statusCode == 200) {
        _loadUsers();
        if (mounted) _toast(context, "创建成功");
      } else {
        final data = jsonDecode(resp.body);
        if (mounted) _toast(context, data["detail"] ?? "创建失败");
      }
    } catch (_) {
      if (mounted) _toast(context, "创建失败");
    }
  }

  List<Widget> _oauthChips(Map<dynamic, dynamic> user) {
    final bindings = user["oauth_bindings"];
    if (bindings is List && bindings.isNotEmpty) {
      return [
        for (final binding in bindings)
          if (binding is Map)
            _providerChip(
              provider: binding["provider"]?.toString() ?? "nextmoe",
              name: binding["name"]?.toString() ?? "",
              userId: binding["user_id"]?.toString() ?? "",
              pending: binding["bound"] != true,
            ),
      ];
    }
    if (user["oauth_user_id"] != null) {
      return [
        _providerChip(
          provider: "nextmoe",
          name: "",
          userId: user["oauth_user_id"].toString(),
          pending: true,
        ),
      ];
    }
    return const [];
  }

  Widget _providerChip({
    required String provider,
    required String name,
    required String userId,
    bool pending = false,
  }) {
    final isHikarinagi = provider == "hikarinagi";
    final label = isHikarinagi ? "Hikarinagi" : "未萌";
    final color = isHikarinagi ? Colors.pink : Colors.indigo;
    final displayName = name.length > 12 ? "${name.substring(0, 12)}…" : name;
    final idLabel = userId.isEmpty ? "" : " (#$userId)";
    final text = pending
        ? "$label · 待绑定$idLabel"
        : "$label · ${displayName.isEmpty ? "已绑定" : displayName}$idLabel";
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: Image.asset(
              sourceIconAsset(provider) ?? nextmoeSourceIcon,
              width: 12,
              height: 12,
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            text,
            style: TextStyle(
              fontSize: 11,
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _plainChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _roleChip(String role) {
    Color color;
    String label;
    switch (role) {
      case "admin":
        color = Colors.blue;
        label = "管理员";
        break;
      default:
        color = Colors.grey;
        label = "普通用户";
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(label,
          style: TextStyle(
              fontSize: 11, color: color, fontWeight: FontWeight.w600)),
    );
  }

  Widget _statusChip(String status) {
    final active = status == "active";
    final color = active ? Colors.green : Colors.red;
    final label = active ? "正常" : "已停用";
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: TextStyle(fontSize: 11, color: color)),
    );
  }

  List<PopupMenuEntry<String>> _buildActions(Map<String, dynamic> u) {
    final role = u["role"]?.toString() ?? "user";
    final isSelf = u["id"] == _currentUserId;
    final actions = <PopupMenuEntry<String>>[];

    if (isSelf) {
      actions.add(const PopupMenuItem(
          enabled: false, value: "", child: Text("（当前登录账号）")));
      return actions;
    }

    actions.add(const PopupMenuItem(
        value: "edit",
        child: ListTile(
          leading: Icon(Icons.edit_outlined),
          title: Text("编辑"),
          dense: true,
          contentPadding: EdgeInsets.zero,
        )));

    if (role == "user") {
      actions.add(const PopupMenuItem(
          value: "set_admin",
          child: ListTile(
            leading:
                Icon(Icons.admin_panel_settings_outlined, color: Colors.blue),
            title: Text("设为管理员"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          )));
    } else if (role == "admin") {
      actions.add(const PopupMenuItem(
          value: "remove_admin",
          child: ListTile(
            leading: Icon(Icons.person_remove_outlined, color: Colors.orange),
            title: Text("取消管理员"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          )));
    }

    if (actions.isNotEmpty) actions.add(const PopupMenuDivider());
    actions.add(const PopupMenuItem(
        value: "delete",
        child: ListTile(
          leading: Icon(Icons.delete_outline, color: Colors.red),
          title: Text("删除", style: TextStyle(color: Colors.red)),
          dense: true,
          contentPadding: EdgeInsets.zero,
        )));

    return actions;
  }

  Future<void> _handleAction(String action, Map<String, dynamic> u) async {
    switch (action) {
      case "edit":
        await _editUser(u);
        break;
      case "set_admin":
        await _setRole(u, "admin");
        break;
      case "remove_admin":
        await _setRole(u, "user");
        break;
      case "delete":
        await _deleteUser(u["id"], u["username"] ?? "");
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: "用户管理",
      subtitle: "管理服务器用户、角色和账号状态",
      leading: const Icon(Icons.manage_accounts_outlined, size: 24),
      scrollable: false,
      padding: EdgeInsets.zero,
      floatingActionButton: FloatingActionButton.small(
        onPressed: _loading ? null : _createUser,
        tooltip: "创建用户",
        child: const Icon(Icons.person_add_outlined),
      ),
      child: _loading && _users.isEmpty
          ? const PagePending(label: '正在读取用户')
          : _users.isEmpty
              ? (_usersError != null
                  ? AppStateView(
                      icon: Icons.error_outline_rounded,
                      title: "无法读取用户",
                      message: _usersError,
                      action: FilledButton(
                        onPressed: _loadUsers,
                        child: const Text("重试"),
                      ),
                    )
                  : const AppStateView(
                      icon: Icons.people_outline,
                      title: "暂无用户",
                      message: "当前服务器还没有可管理的用户",
                    ))
              : ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  itemCount: _users.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (ctx, i) {
                    final u = _users[i];
                    final role = u["role"]?.toString() ?? "user";
                    final status = u["status"]?.toString() ?? "active";
                    final isSelf = u["id"] == _currentUserId;
                    final actions = _buildActions(u);
                    return Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: cardBg(context),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: cardBorder(context)),
                      ),
                      child: Row(
                        children: [
                          CircleAvatar(
                            radius: 18,
                            backgroundColor:
                                Theme.of(context).colorScheme.primaryContainer,
                            child: Text(
                              (u["username"] ?? "?")[0].toUpperCase(),
                              style: TextStyle(
                                  fontSize: 14,
                                  color: Theme.of(context).colorScheme.primary),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text(u["username"] ?? "",
                                        style: const TextStyle(
                                            fontWeight: FontWeight.w500,
                                            fontSize: 15)),
                                    if (isSelf) ...[
                                      const SizedBox(width: 6),
                                      Text("(我)",
                                          style: TextStyle(
                                              fontSize: 12,
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .primary)),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Wrap(spacing: 6, runSpacing: 6, children: [
                                  _roleChip(role),
                                  _statusChip(status),
                                  ..._oauthChips(u),
                                  if (u["password_set"] == false)
                                    _plainChip("无本地密码", Colors.orange),
                                ]),
                              ],
                            ),
                          ),
                          if (actions.isNotEmpty &&
                              !(actions.length == 1 &&
                                  actions.first is PopupMenuItem &&
                                  (actions.first as PopupMenuItem).enabled ==
                                      false))
                            PopupMenuButton<String>(
                              enabled: !_loading,
                              onSelected: (action) => _handleAction(action, u),
                              itemBuilder: (_) => actions,
                              icon: const Icon(Icons.more_vert, size: 20),
                            ),
                        ],
                      ),
                    );
                  },
                ),
    );
  }
}

Future<void> _toast(BuildContext ctx, String msg) => showFeedbackDialog(ctx, msg);
