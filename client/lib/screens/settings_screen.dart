/// Settings screen with menu-like sub-pages.
library;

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
import 'update_center_screen.dart';
import '../services/client_update_service.dart';
import '../widgets/source_dialogs.dart';
import '../widgets/scraper_controls.dart';
import '../services/api_response_utils.dart';
import '../services/logger_service.dart';

part 'settings/download.dart';
part 'settings/window.dart';
part 'settings/users.dart';
part 'settings/scan.dart';
part 'settings/scrapers.dart';
part 'settings/directories.dart';
part 'settings/scan_progress.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late ApiClient _api;
  bool _isAdmin = false;
  String _serverVersion = "";
  bool _profileChanged = false;

  @override
  void initState() {
    super.initState();
    _api = context.read<GameProvider>().api;
    _isAdmin = _api.cachedIsAdmin ?? false;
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
                    Consumer<ClientUpdateService>(builder: (context, client, _) =>
                      ListenableBuilder(listenable: updates, builder: (context, _) {
                        final authorized = _isAdmin && updates.visible;
                        return _menuItem(
                          Icons.system_update_alt_rounded,
                          Theme.of(context).colorScheme.primary,
                          '更新中心',
                          client.busy || client.ready ? client.headline
                              : client.available && !client.ignored ? '客户端有新版本 · ${client.release!.version}'
                              : authorized && updates.running ? updates.task!.message
                              : authorized && updates.available ? '服务端有新版本 · ${updates.target!.version}'
                              : authorized ? '客户端与服务端更新、切换通道' : '检查客户端版本、切换更新通道',
                          () async {
                            await openUpdateCenter(context);
                            if (mounted && updates.current) await _loadServerVersion();
                          },
                        );
                      })),
                  ]),
                  const SizedBox(height: 24),
                  _sectionHeader("服务端", Icons.dns_outlined),
                  const SizedBox(height: 8),
                  _menuCard([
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
                  ]),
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


Future<void> _toast(BuildContext ctx, String msg) => showFeedbackDialog(ctx, msg);
