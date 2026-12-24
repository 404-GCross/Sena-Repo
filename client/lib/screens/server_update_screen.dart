import 'package:flutter/material.dart';

import '../services/api_response_utils.dart';
import '../services/server_update_service.dart';
import '../utils/theme_utils.dart';
import '../utils/version.dart';
import '../widgets/app_dialog.dart';
import '../widgets/app_shell.dart';
import '../widgets/feedback_dialog.dart';

const _descriptions = {
  'release': '跟随稳定发布，适合长期使用。',
  'beta': '提前试用下一版功能，可能遇到问题。',
  'dev': '跟随已通过构建并发布的开发版。',
};
const _stages = ['check', 'backup', 'download', 'prepare', 'restart', 'verify'];
const _protection =
    '切换版本前在服务器本地备份数据库、配置及关联图片。备份校验失败时停止更新。新版本启动失败时会尝试回滚程序、数据库和配置。';

class ServerUpdateScreen extends StatefulWidget {
  const ServerUpdateScreen({super.key, required this.service});
  final ServerUpdateService service;
  @override
  State<ServerUpdateScreen> createState() => _ServerUpdateScreenState();
}

class _ServerUpdateScreenState extends State<ServerUpdateScreen> {
  ServerUpdateService get service => widget.service;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !service.running) _check();
    });
  }

  Future<void> _check({String? channel, bool manual = false}) async {
    if (service.loading) return;
    await service.refresh(selected: channel, manual: manual);
    if (!mounted || !service.current) return;
    if (service.error != null) {
      await showFeedbackDialog(
        context,
        service.error!,
        title: '检查更新失败',
        error: true,
      );
    } else if (manual &&
        service.supported &&
        !service.running &&
        service.target != null) {
      await showFeedbackDialog(context, _headline, title: '检查完成');
    }
  }

  Future<void> _channel() async {
    var choice = service.target?.channel ?? service.channel;
    final selected = await showAppDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AppDialog(
          section: '服务端更新　/　更新设置',
          title: '选择更新通道',
          width: 420,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, choice),
              child: const Text('查看目标版本'),
            ),
          ],
          child: RadioGroup<String>(
            groupValue: choice,
            onChanged: (v) {
              if (v != null) setDialogState(() => choice = v);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.only(bottom: 12),
                  child: Text('先查看目标版本，确认更新成功后再保存通道。'),
                ),
                for (final entry in updateChannels.entries)
                  DialogRadioCard<String>(
                    value: entry.key,
                    selected: entry.key == choice,
                    title:
                        '${entry.value}${entry.key == service.channel ? ' · 当前' : ''}',
                    description: _descriptions[entry.key]!,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (mounted && selected != null) await _check(channel: selected);
  }

  Future<void> _start() async {
    final target = service.target!;
    final channelOnly = target.sha == target.currentSha;
    final confirmed = await confirmAppAction(
      context,
      section: '服务端　/　更新确认',
      title: channelOnly
          ? '切换更新通道？'
          : target.channel == service.channel
          ? '现在更新服务端？'
          : '切换通道并更新？',
      message: channelOnly
          ? '当前提交与目标相同，仅保存后续更新通道，无需重启。'
          : '$_protection\n\n更新时写入操作会暂停，重启时所有客户端会短暂断开，当前客户端将自动重连。',
      item:
          '当前版本　${versionLabel(service.version)} · ${updateChannels[service.channel]}\n目标版本　${target.version} · ${updateChannels[target.channel]}',
      action: channelOnly ? '确认切换' : '确认更新',
    );
    if (!mounted || confirmed != true || !service.current) return;
    try {
      await service.start(target);
    } catch (e) {
      if (!mounted || !service.current) return;
      await service.refresh(statusOnly: true);
      if (mounted && !service.running) {
        await showFeedbackDialog(
          context,
          e is ApiResponseException ? e.message : '未收到更新确认，请先刷新任务状态。',
          title: '未能确认更新',
          error: true,
        );
      }
    }
  }

  String get _headline {
    if (service.deployment == 'docker') return 'Docker 部署';
    if (!service.supported) return '需要部署者启用';
    if (service.running) return '正在更新服务端';
    final target = service.target;
    if (target == null) return service.loading ? '正在检查更新' : '当前版本';
    if (target.blocked.isNotEmpty) return '此版本不可安装';
    if (target.channel != service.channel) return '切换更新通道';
    return service.available ? '发现新版本' : '已是最新版本';
  }

  Widget _summary(bool narrow) {
    final target = service.target;
    final channel = target?.channel ?? service.channel;
    final cs = Theme.of(context).colorScheme;
    final action = service.available && !service.running
        ? FilledButton.icon(
            onPressed: service.loading || service.busy || service.error != null
                ? null
                : _start,
            icon: const Icon(Icons.download_rounded, size: 18),
            label: Text(
              service.busy
                  ? '暂不可更新'
                  : target!.channel == service.channel
                  ? '立即更新'
                  : target.sha == target.currentSha
                  ? '切换通道'
                  : '切换并更新',
            ),
          )
        : null;
    return AppSurface(
      padding: EdgeInsets.all(narrow ? 15 : 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Image.asset(
                'assets/icon.png',
                width: narrow ? 55 : 78,
                height: narrow ? 55 : 78,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          _headline,
                          style: narrow ? AppText.title : AppText.headline,
                        ),
                        if (updateChannels.containsKey(channel))
                          AppStatusPill(
                            icon: Icons.call_split_rounded,
                            label: updateChannels[channel]!,
                            color: channel == 'release'
                                ? Colors.green.shade700
                                : Colors.orange.shade800,
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 7,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          versionLabel(service.version),
                          style: AppText.bodyMedium.copyWith(
                            color: subTextColor(context),
                          ),
                        ),
                        if (service.running ||
                            (target != null &&
                                target.sha != target.currentSha)) ...[
                          Icon(
                            Icons.arrow_forward_rounded,
                            size: 16,
                            color: hintColor(context),
                          ),
                          Text(
                            service.running
                                ? service.task!.version
                                : target!.version,
                            style: AppText.bodyMedium.copyWith(
                              fontWeight: FontWeight.w700,
                              color: cs.primary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (!narrow && action != null) action,
            ],
          ),
          if (narrow && action != null) ...[const SizedBox(height: 12), action],
          if (service.arch.isNotEmpty) ...[
            const Divider(height: 26),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 9,
              runSpacing: 6,
              children: [
                _caption(
                  Icons.dns_outlined,
                  '${service.deployment == 'docker'
                      ? 'Docker'
                      : service.supported
                      ? 'Linux · systemd'
                      : 'Linux'} · ${service.arch}',
                ),
                _caption(
                  service.reconnecting ? Icons.sync : Icons.circle,
                  service.reconnecting ? '等待重连' : '服务正常',
                  color: service.reconnecting ? cs.primary : Colors.teal,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _caption(IconData icon, String text, {Color? color}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(
        icon,
        size: icon == Icons.circle ? 8 : 16,
        color: color ?? hintColor(context),
      ),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          text,
          style: AppText.label.copyWith(color: subTextColor(context)),
        ),
      ),
    ],
  );

  Widget _heading(IconData icon, String label) => Row(
    children: [
      Icon(icon, size: 20, color: Theme.of(context).colorScheme.primary),
      const SizedBox(width: 8),
      Expanded(child: Text(label, style: AppText.section)),
    ],
  );

  Widget _options() => AppTileGroup(
    radius: AppRadius.lg,
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 15, 16, 5),
          child: _heading(Icons.tune, '更新设置'),
        ),
        ListTile(
          leading: const Icon(Icons.call_split_rounded, size: 19),
          title: const Text('更新通道', style: AppText.bodyMedium),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                updateChannels[service.target?.channel ?? service.channel] ??
                    '未知',
                style: TextStyle(color: Theme.of(context).colorScheme.primary),
              ),
              const Icon(Icons.chevron_right_rounded, size: 19),
            ],
          ),
          onTap: service.loading ? null : _channel,
        ),
        const Divider(height: 1, indent: 16, endIndent: 16),
        SwitchListTile(
          secondary: const Icon(Icons.notifications_none, size: 19),
          title: const Text('启动时检查更新', style: AppText.bodyMedium),
          value: service.automatic,
          onChanged: (v) async {
            try {
              await service.setAutomatic(v);
            } catch (_) {
              if (mounted) {
                await showFeedbackDialog(context, '无法保存启动检查设置', error: true);
              }
            }
          },
        ),
        const Divider(height: 1, indent: 16, endIndent: 16),
        ListTile(
          leading: const Icon(Icons.verified_user_outlined, size: 19),
          title: const Text('更新保护', style: AppText.bodyMedium),
          trailing: const Icon(Icons.chevron_right_rounded, size: 19),
          onTap: () => showFeedbackDialog(context, _protection, title: '备份与回滚'),
        ),
      ],
    ),
  );

  Widget _notes() {
    final target = service.target;
    return AppSurface(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _heading(Icons.description_outlined, '更新内容'),
          if (target != null) ...[
            const SizedBox(height: 6),
            Text(
              target.date.split('T').first,
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
          ],
          const SizedBox(height: 10),
          if (service.loading)
            const LinearProgressIndicator()
          else
            SelectableText(
              target?.notes.isNotEmpty == true ? target!.notes : '暂无更新说明',
              style: AppText.bodySmall.copyWith(height: 1.65),
            ),
        ],
      ),
    );
  }

  Widget _progress(ServerUpdateTask task) {
    final index = _stages.indexOf(task.stage);
    return AppSurface(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _heading(
            Icons.system_update_alt,
            service.reconnecting ? '连接暂时中断，正在自动重连' : task.message,
          ),
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
          const SizedBox(height: 10),
          Text(
            '${index >= 0 ? '阶段 ${index + 1} / ${_stages.length}' : '正在回滚'}${task.backup ? '　·　已校验更新前备份' : ''}',
            style: AppText.bodySmall,
          ),
          const SizedBox(height: 6),
          const Text('任务由服务器独立执行，可以离开此页面。', style: AppText.bodySmall),
        ],
      ),
    );
  }

  Widget _record(ServerUpdateTask task) => AppTileGroup(
    radius: AppRadius.lg,
    child: ListTile(
      leading: Icon(
        Icons.history,
        color: Theme.of(context).colorScheme.primary,
      ),
      title: const Text('最近一次更新', style: AppText.bodyMedium),
      subtitle: Text(
        '${task.time.toString().substring(0, 16)} · ${task.version}',
        style: AppText.label,
      ),
      trailing: Text(
        task.label,
        style: AppText.label.copyWith(
          color: task.status == 'success'
              ? Colors.teal
              : Colors.orange.shade900,
        ),
      ),
      onTap: () => showFeedbackDialog(
        context,
        '${task.message}\n目标版本：${task.version}\n任务：${task.id}${task.backup ? '\n更新前备份已校验' : ''}',
        title: task.label,
        error: task.status != 'success',
      ),
    ),
  );

  Widget _guide() {
    final docker = service.deployment == 'docker';
    return AppSurface(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _heading(
            docker ? Icons.inventory_2_outlined : Icons.lock_outline,
            docker ? '请在宿主机上更新' : '首次启用远程更新',
          ),
          const SizedBox(height: 10),
          SelectableText(
            docker
                ? '请部署者在宿主机拉取对应通道的镜像，保留现有卷映射和环境变量重建容器。\n\nDocker Compose：\ndocker compose pull\ndocker compose up -d'
                : '请部署者在 Linux 服务器上手动升级一次，再为指定的管理员授权。\n\nsudo senacli update\nsudo senacli update-access grant <用户名>\n\n完成后重新打开此页面。',
            style: AppText.bodyMedium.copyWith(height: 1.65),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: service,
    builder: (context, _) {
      final working = service.running && service.error == null;
      final message =
          service.error ??
          (service.busy && !working
              ? '正在执行扫描或刮削任务，请等待任务完成后重新检查。'
              : service.target?.blocked ?? '');
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: AppBackdrop(
          child: Column(
            children: [
              AppPageHeader(
                title: '服务端更新',
                showTitle: true,
                showBack: true,
                actions: [
                  if (working)
                    _caption(Icons.sync, '更新中')
                  else
                    TextButton.icon(
                      onPressed: service.loading
                          ? null
                          : () => _check(manual: true),
                      icon: const Icon(Icons.refresh, size: 18),
                      label: Text(service.supported ? '检查更新' : '刷新状态'),
                    ),
                ],
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 960),
                      child: LayoutBuilder(
                        builder: (context, bounds) {
                          final narrow = bounds.maxWidth < 600;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (message.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 14),
                                  child: AppSurface(
                                    padding: const EdgeInsets.all(14),
                                    child: _caption(
                                      Icons.info_outline,
                                      message,
                                      color: Colors.orange,
                                    ),
                                  ),
                                ),
                              if (!service.visible) ...[
                                if (service.error == null)
                                  const PagePending(label: '正在核对更新权限'),
                              ] else ...[
                                _summary(narrow),
                                const SizedBox(height: 14),
                                if (!service.supported)
                                  _guide()
                                else if (service.running)
                                  _progress(service.task!)
                                else ...[
                                  if (narrow) ...[
                                    _notes(),
                                    const SizedBox(height: 12),
                                    _options(),
                                  ] else
                                    IntrinsicHeight(
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          Expanded(child: _notes()),
                                          const SizedBox(width: 14),
                                          Expanded(child: _options()),
                                        ],
                                      ),
                                    ),
                                  if (service.target != null &&
                                      service.target!.channel !=
                                          service.channel)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 12),
                                      child: Text(
                                        '当前仍为${updateChannels[service.channel]}，成功后才会切换通道。',
                                        style: AppText.label,
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  if (service.task != null) ...[
                                    const SizedBox(height: 14),
                                    _record(service.task!),
                                  ],
                                ],
                              ],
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
}
