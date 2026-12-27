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
const _legacyStages = [
  'check',
  'backup',
  'download',
  'prepare',
  'restart',
  'verify',
];
const _stageNames = {
  'check': '检查更新',
  'download': '下载服务端',
  'prepare': '准备环境',
  'backup': '备份数据',
  'restart': '重启服务',
  'verify': '验证版本',
  'rollback': '恢复旧版本',
};

String _duration(int seconds) {
  if (seconds < 1) return '不足 1 秒';
  if (seconds < 60) return '$seconds 秒';
  return '${seconds ~/ 60} 分 ${seconds % 60} 秒';
}

String _size(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';

String _transferSummary(ServerUpdateTask task) {
  final info = task.transfer;
  if (info.isEmpty) return '';
  final downloading = task.running && task.stage == 'download';
  return [
    if (!downloading) info['source'] == 'mirror' ? '镜像源' : '官方源',
    if (info['attempt'] case final int n) '来源 $n / ${info['attempts']}',
    if (info['reconnect'] case final String reason when reason.isNotEmpty)
      '$reason，重试 1 次',
    if (info['bytes'] case final int bytes when bytes > 0) _size(bytes),
    if (info['speed'] case final int speed
        when downloading && speed > 0 && task.lastProgress < 4)
      '${_size(speed)}/s',
    if (info['seconds'] case final int seconds) '下载耗时 ${_duration(seconds)}',
  ].join('　·　');
}

const _protection =
    '切换版本前在服务器本地备份数据库、配置及关联图片。备份校验失败时停止更新。新版本启动失败时会尝试回滚程序、数据库和配置。';

class ServerUpdateScreen extends StatefulWidget {
  const ServerUpdateScreen({super.key, required this.service, this.tabs});
  final ServerUpdateService service;
  final Widget? tabs;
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
          : '$_protection\n\n备份和切换时写入操作会暂停，重启时所有客户端会短暂断开，当前客户端将自动重连。',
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
    final number = task.stageIndex ?? (_legacyStages.indexOf(task.stage) + 1);
    final reconnecting = service.reconnecting;
    final transfer = _transferSummary(task);
    final progress = reconnecting ? null : task.fraction;
    final cs = Theme.of(context).colorScheme;
    return AppSurface(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _heading(
            Icons.system_update_alt,
            reconnecting ? '连接暂时中断，正在自动重连' : task.message,
          ),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: progress),
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 5,
            children: [
              Text(
                number >= 1 && number <= 6 ? '阶段 $number / 6' : '正在回滚',
                style: AppText.bodySmall,
              ),
              if (progress != null)
                Text(
                  '${task.done} / ${task.total} ${task.stage == 'backup' ? '个文件' : '个对象'} · ${(progress * 100).floor()}%',
                  style: AppText.bodySmall.copyWith(color: cs.primary),
                ),
              if (task.backup)
                _caption(
                  Icons.check_circle_outline,
                  '已校验更新前备份',
                  color: Colors.teal,
                ),
            ],
          ),
          if (transfer.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(transfer, style: AppText.bodySmall),
            ),
          if (task.retry?.isNotEmpty == true)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: _caption(
                Icons.swap_horiz_rounded,
                '${task.retry}，已切换镜像源',
                color: Colors.orange,
              ),
            ),
          const Divider(height: 26),
          Wrap(
            spacing: 14,
            runSpacing: 6,
            children: [
              if (task.startedAt != null)
                _caption(Icons.schedule, '总耗时 ${_duration(task.elapsed)}'),
              if (task.stageStartedAt != null)
                Text(
                  '本阶段 ${_duration(task.stageElapsed)}',
                  style: AppText.label.copyWith(color: subTextColor(context)),
                ),
            ],
          ),
          if (!reconnecting &&
              task.stage == 'download' &&
              task.lastProgress >= 4)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '已 ${_duration(task.lastProgress)} 未收到新的传输进度',
                style: AppText.bodySmall.copyWith(
                  color: Colors.orange.shade900,
                ),
              ),
            ),
          const SizedBox(height: 6),
          Text(
            task.stageIndex != null &&
                    ['download', 'prepare'].contains(task.stage) &&
                    !reconnecting
                ? '游戏库仍可写入，备份时暂停。'
                : '任务由服务器独立执行，可以离开此页面。',
            style: AppText.bodySmall,
          ),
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
        [
          task.message,
          '目标版本：${task.version}',
          '任务：${task.id}',
          if (task.status != 'success')
            '结束阶段：${_stageNames[task.stage] ?? task.stage}',
          if (task.startedAt != null) '总耗时：${_duration(task.elapsed)}',
          if (task.transfer.isNotEmpty) _transferSummary(task),
          if (task.retry?.isNotEmpty == true) '${task.retry}，已切换镜像源',
          if (task.backup) '更新前备份已校验',
        ].join('\n'),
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
                : '请部署者在 Linux 服务器上升级一次。安装脚本会自动配置首个或唯一的管理员；有多个管理员时，请在终端选择授权账号。\n\nsudo senacli update\n\n完成后重新打开此页面。',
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
                title: widget.tabs == null ? '服务端更新' : '更新中心',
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
              if (widget.tabs != null) widget.tabs!,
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
