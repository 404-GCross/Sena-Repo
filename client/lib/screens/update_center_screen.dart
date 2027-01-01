import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/game_provider.dart';
import '../services/client_update_service.dart';
import '../services/download_service.dart' show downloadDuration;
import '../services/server_update_service.dart';
import '../utils/theme_utils.dart';
import '../widgets/app_dialog.dart';
import '../widgets/app_shell.dart';
import '../widgets/feedback_dialog.dart';
import 'server_update_screen.dart';

void startClientUpdates(BuildContext context) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (context.mounted) context.read<ClientUpdateService?>()?.startup();
  });
}

Future<void> openUpdateCenter(BuildContext context, {bool connected = true}) {
  final games = connected ? context.read<GameProvider?>() : null;
  final admin = games?.api.cachedIsAdmin == true && games?.api.accessToken != null;
  return Navigator.push<void>(
    context,
    MaterialPageRoute(builder: (_) => UpdateCenterScreen(server: admin ? games!.updates : null)),
  );
}

Future<void> showClientUpdateNotice(BuildContext context, ClientNotice kind, String message) async {
  final client = context.read<ClientUpdateService>();
  if (kind == ClientNotice.failed || kind == ClientNotice.installed) {
    await showFeedbackDialog(
      context,
      message,
      title: '客户端更新',
      error: kind == ClientNotice.failed || !message.startsWith('客户端更新成功'),
    );
    return;
  }
  final target = client.release;
  if (target == null) return;
  final downloaded = kind == ClientNotice.downloaded;
  if (client.centerOpen) {
    if (downloaded) {
      await showFeedbackDialog(context, '$message 已通过 SHA-256 校验。请在客户端页面确认安装。', title: '更新包已就绪');
    }
    return;
  }
  final choice = await showAppDialog<String>(
    context: context,
    builder: (ctx) => AppDialog(
      title: downloaded ? '更新包已就绪' : '发现客户端新版本',
      section: '更新中心　/　${clientChannels[target.channel]}',
      width: 450,
      actions: [
        if (!downloaded)
          TextButton(onPressed: () => Navigator.pop(ctx, 'ignore'), child: const Text('忽略此版本')),
        OutlinedButton(onPressed: () => Navigator.pop(ctx), child: const Text('稍后提醒')),
        FilledButton(onPressed: () => Navigator.pop(ctx, 'open'), child: const Text('查看更新')),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('${client.installedVersion}  →  ${target.version}', style: AppText.title),
          const SizedBox(height: 10),
          Text(
            downloaded
                ? '安装包已通过 SHA-256 校验，确认后才会安装。'
                : target.notes.isNotEmpty
                ? target.notes
                : '可在更新中心查看版本详情。',
            maxLines: 7,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    ),
  );
  if (!context.mounted) return;
  if (choice == 'open') await openUpdateCenter(context);
  if (choice == 'ignore' && client.release == target) {
    try {
      await client.configure(ignore: true);
    } catch (_) {
      if (context.mounted) await showFeedbackDialog(context, '无法保存忽略设置', error: true);
    }
  }
}

String _size(int bytes) => bytes < 1048576
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / 1048576).toStringAsFixed(1)} MiB';

class UpdateCenterScreen extends StatefulWidget {
  const UpdateCenterScreen({super.key, this.server});
  final ServerUpdateService? server;
  @override
  State<UpdateCenterScreen> createState() => _UpdateCenterScreenState();
}

class _UpdateCenterScreenState extends State<UpdateCenterScreen> {
  late final ClientUpdateService client;
  bool _server = false;

  @override
  void initState() {
    super.initState();
    client = context.read<ClientUpdateService>();
    client.centerOpen = true;
    final server = widget.server;
    _server = server?.running == true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (server != null && server.current && !server.visible && !server.loading) {
        unawaited(server.refresh(statusOnly: true));
      }
      await client.initialized;
      if (!mounted || client.busy || client.ready || client.state == ClientUpdateState.paused) {
        return;
      }
      if (client.lastCheck == null || DateTime.now().difference(client.lastCheck!).inMinutes >= 5) {
        await client.check();
      }
    });
  }

  @override
  void dispose() {
    client.centerOpen = false;
    super.dispose();
  }

  Future<void> _check() async {
    await client.check();
    if (!mounted || _server && widget.server?.visible == true) return;
    await showFeedbackDialog(
      context,
      client.error ??
          client.release?.blocked ??
          '${client.headline} · ${client.release?.version ?? client.installedVersion}',
      title: client.error != null ? '检查更新失败' : '检查完成',
      error: client.error != null,
    );
  }

  Future<void> _save(Future<void> change) async {
    try {
      await change;
    } catch (_) {
      if (mounted) await showFeedbackDialog(context, '保存更新设置失败', error: true);
    }
  }

  Future<void> _choice({required bool channel}) async {
    final choices = channel ? clientChannels : clientSources;
    final current = channel ? client.channel : client.source;
    var selected = current;
    final result = await showAppDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, refresh) => AppDialog(
          section: '客户端更新　/　更新设置',
          title: channel ? '选择更新通道' : '选择下载来源',
          width: 430,
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, selected),
              child: Text(channel ? '保存并检查' : '保存'),
            ),
          ],
          child: RadioGroup<String>(
            groupValue: selected,
            onChanged: (value) {
              if (value != null) refresh(() => selected = value);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    channel ? '只更改这台设备的客户端通道。切换后立即检查，安装前仍需确认。' : '版本信息和校验值始终来自 GitHub 官方发布记录。',
                  ),
                ),
                for (final choice in choices.entries)
                  DialogRadioCard<String>(
                    value: choice.key,
                    selected: selected == choice.key,
                    title: '${choice.value}${choice.key == current ? ' · 当前' : ''}',
                    description: const {
                      'release': '稳定发布，适合日常使用。',
                      'beta': '提前试用 Beta、RC 等预发布版本。',
                      'dev': '跟随最新构建成功的开发版。',
                      'auto': '优先使用 GitHub，下载停滞或失败时自动切换。',
                      'github': '仅从 GitHub 官方源下载安装包。',
                      'mirror': '使用 gh-proxy.com 下载，完成后核对官方摘要。',
                    }[choice.key]!,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted || result == null || client.busy) return;
    await _save(
      client.configure(newChannel: channel ? result : null, newSource: channel ? null : result),
    );
    if (mounted && channel && client.error != null) {
      await showFeedbackDialog(
        context,
        client.error!,
        title: '已保存${clientChannels[client.channel]}通道',
      );
    }
  }

  Future<void> _install() async {
    final target = client.release!;
    final confirm = await confirmAppAction(
      context,
      section: '更新中心　/　客户端',
      title: '现在安装客户端更新？',
      item: '${client.installedVersion}  →  ${target.version}\n${client.build!.label}',
      message: switch (client.build!.package) {
        ClientPackage.apk => '将打开 Android 系统安装器，请按提示覆盖安装。',
        ClientPackage.dmg => '将打开已校验的 DMG。请退出客户端，再将新版 Sena Repo 拖到「应用程序」替换旧版。',
        ClientPackage.deb || ClientPackage.rpm => '将使用系统软件安装器，请按系统提示完成更新。',
        _ => '确认后将退出客户端，更新程序并重新启动。请先保存正在编辑的内容。',
      },
      action: '确认安装',
    );
    if (!mounted || confirm != true) return;
    if (widget.server?.running == true) {
      await showFeedbackDialog(context, '服务端正在更新，请等待重连后再安装。', title: '暂时无法安装');
      return;
    }
    try {
      final result = await client.install(target);
      if (mounted && result != null) await showFeedbackDialog(context, result, title: '客户端更新');
    } on UpdateFailure catch (e) {
      if (mounted) await showFeedbackDialog(context, e.message, title: '安装未完成', error: true);
    }
  }

  Widget _tabs() => Center(
    child: Padding(
      padding: const EdgeInsets.only(top: 12),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: AppSegmentedTabs(
          tabs: const [
            AppSegmentedTab(0, Icons.devices_outlined, '客户端'),
            AppSegmentedTab(1, Icons.dns_outlined, '服务端'),
          ],
          selectedIndex: _server ? 1 : 0,
          onChanged: (index) => setState(() => _server = index == 1),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([client, widget.server]),
    builder: (context, _) {
      final server = widget.server;
      final tabs = server != null && server.visible;
      if (tabs && _server) return ServerUpdateScreen(service: server, tabs: _tabs());
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: AppBackdrop(
          child: Column(
            children: [
              AppPageHeader(
                title: '更新中心',
                showTitle: true,
                showBack: true,
                actions: [
                  TextButton.icon(
                    onPressed: client.busy ? null : _check,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('检查更新'),
                  ),
                ],
              ),
              if (tabs) _tabs(),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 960),
                      child: LayoutBuilder(
                        builder: (context, bounds) {
                          final narrow = bounds.maxWidth < 620;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _summary(narrow),
                              const SizedBox(height: 14),
                              if (narrow) ...[
                                _options(),
                                const SizedBox(height: 14),
                                _notes(),
                              ] else
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(child: _notes()),
                                    const SizedBox(width: 14),
                                    Expanded(child: _options()),
                                  ],
                                ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _summary(bool narrow) {
    final target = client.release;
    final cs = Theme.of(context).colorScheme;
    final message = client.error ?? target?.blocked;
    final processing = client.downloading || client.state == ClientUpdateState.verifying;
    final remaining = (target?.size ?? 0) - client.received;
    return AppSurface(
      padding: EdgeInsets.all(narrow ? 16 : 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Image.asset('assets/icon.png', width: narrow ? 54 : 76, height: narrow ? 54 : 76),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(client.headline, style: narrow ? AppText.title : AppText.headline),
                        AppStatusPill(
                          icon: Icons.call_split_rounded,
                          label: clientChannels[client.channel]!,
                          color: client.channel == 'release'
                              ? Colors.green.shade700
                              : Colors.orange.shade800,
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 7,
                      runSpacing: 4,
                      children: [
                        Text(
                          '客户端  ${client.installedVersion}',
                          style: AppText.bodyMedium.copyWith(color: subTextColor(context)),
                        ),
                        if (target != null && !target.current)
                          Text(
                            '→  ${target.version}',
                            style: AppText.bodyMedium.copyWith(
                              color: cs.primary,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (client.build != null) ...[
            const Divider(height: 26),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              runSpacing: 8,
              children: [
                Text(client.build!.label, style: AppText.label),
                if (target != null)
                  Text(
                    '${target.published.toLocal().toString().substring(0, 16)}  ·  ${_size(target.size)}',
                    style: AppText.label,
                  ),
              ],
            ),
          ],
          if (message != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: SelectableText(message, style: AppText.bodySmall.copyWith(color: cs.error)),
            ),
          if (client.checking || client.state == ClientUpdateState.installing) ...[
            const SizedBox(height: 16),
            const LinearProgressIndicator(),
          ],
          if (target != null && (processing || client.state == ClientUpdateState.paused)) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(
              value: client.received / target.size,
              borderRadius: BorderRadius.circular(6),
              minHeight: 6,
            ),
            const SizedBox(height: 8),
            Text(
              [
                '${(client.received * 100 / target.size).toStringAsFixed(1)}%  ·  ${_size(client.received)} / ${_size(target.size)}',
                if (client.speed > 0) '${_size(client.speed)}/s',
                if (client.speed > 0 && remaining > 0)
                  '剩余 ${downloadDuration(Duration(seconds: (remaining / client.speed).ceil()))}',
              ].join('  ·  '),
              style: AppText.label,
            ),
          ],
          if (client.activeSource != null) ...[
            const SizedBox(height: 8),
            Text(
              [
                clientSources[client.activeSource]!,
                if (client.attempt > 1) '第 ${client.attempt} 次尝试',
                '用时 ${downloadDuration(client.elapsed.elapsed)}',
                if (client.retryReason != null) '${client.retryReason}',
              ].join('  ·  '),
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          if (client.ready) ...[
            const SizedBox(height: 8),
            const Text('SHA-256 校验通过，等待确认安装。', style: AppText.bodySmall),
          ],
          if (client.available && (!client.busy || client.downloading)) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 6,
              children: [
                if (client.downloading)
                  OutlinedButton.icon(
                    onPressed: client.pause,
                    icon: const Icon(Icons.pause),
                    label: const Text('暂停下载'),
                  )
                else if (client.ready)
                  FilledButton.icon(
                    onPressed: _install,
                    icon: const Icon(Icons.system_update),
                    label: const Text('安装更新'),
                  )
                else
                  FilledButton.icon(
                    onPressed: () => client.download(),
                    icon: const Icon(Icons.download_rounded),
                    label: Text(
                      client.state == ClientUpdateState.paused
                          ? '继续下载'
                          : client.error != null
                          ? '重试下载'
                          : '下载更新',
                    ),
                  ),
                if (!client.busy && !client.ready)
                  TextButton(
                    onPressed: () => _save(client.configure(ignore: !client.ignored)),
                    child: Text(client.ignored ? '恢复提醒' : '忽略此版本'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _heading(IconData icon, String text) => Row(
    children: [
      Icon(icon, size: 20, color: Theme.of(context).colorScheme.primary),
      const SizedBox(width: 8),
      Text(text, style: AppText.section),
    ],
  );

  Widget _notes() => AppSurface(
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(Icons.article_outlined, '更新内容'),
        const SizedBox(height: 12),
        SelectableText(
          client.release?.notes.isNotEmpty == true
              ? client.release!.notes
              : client.checking
              ? '正在获取更新说明…'
              : '此通道暂无更新说明。',
          style: AppText.bodyMedium.copyWith(height: 1.6),
        ),
      ],
    ),
  );

  Widget _options() {
    Widget item(IconData icon, String label, String text, bool channel) => ListTile(
      leading: Icon(icon, size: 19),
      title: Text(label, style: AppText.bodyMedium),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, style: TextStyle(color: Theme.of(context).colorScheme.primary)),
          const Icon(Icons.chevron_right_rounded, size: 19),
        ],
      ),
      onTap: client.busy ? null : () => _choice(channel: channel),
    );
    return AppTileGroup(
      radius: AppRadius.lg,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
            child: _heading(Icons.tune, '更新设置'),
          ),
          item(Icons.call_split_rounded, '更新通道', clientChannels[client.channel]!, true),
          item(Icons.cloud_download_outlined, '下载来源', clientSources[client.source]!, false),
          const Divider(height: 1, indent: 16, endIndent: 16),
          SwitchListTile(
            title: const Text('启动时检查更新', style: AppText.bodyMedium),
            value: client.automatic,
            onChanged: client.busy ? null : (v) => _save(client.configure(startupCheck: v)),
          ),
          SwitchListTile(
            title: const Text('自动下载更新包', style: AppText.bodyMedium),
            subtitle: const Text('安装前始终需要确认'),
            value: client.autoDownload,
            onChanged: client.busy || !client.automatic
                ? null
                : (v) => _save(client.configure(downloadAutomatically: v)),
          ),
          if (Platform.isAndroid && client.autoDownload)
            SwitchListTile(
              title: const Text('仅在 Wi-Fi 下自动下载', style: AppText.bodyMedium),
              value: client.wifiOnly,
              onChanged: client.busy || !client.automatic
                  ? null
                  : (v) => _save(client.configure(wifi: v)),
            ),
        ],
      ),
    );
  }
}
