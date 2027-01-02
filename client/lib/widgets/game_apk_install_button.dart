import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/log_models.dart';
import '../services/download_service.dart';
import '../services/logger_service.dart';
import 'feedback_dialog.dart';

class GameApkInstallButton extends StatefulWidget {
  const GameApkInstallButton({super.key, required this.task, this.style});

  final DownloadTask task;
  final ButtonStyle? style;

  static bool available(BuildContext context, DownloadTask task) =>
      Theme.of(context).platform == TargetPlatform.android &&
      task.state == DownloadStatus.done &&
      task.isApk &&
      (task.outputPath?.toLowerCase().endsWith('.apk') ?? false);

  @override
  State<GameApkInstallButton> createState() => _GameApkInstallButtonState();
}

class _GameApkInstallButtonState extends State<GameApkInstallButton> {
  static const _channel = MethodChannel('com.github.senarepo/installer');
  bool _opening = false;

  Future<void> _install() async {
    final task = widget.task;
    if (_opening || !GameApkInstallButton.available(context, task)) return;
    setState(() => _opening = true);
    try {
      final started = await _channel.invokeMethod<bool>('installApk', {
        'filePath': task.outputPath!,
      });
      final opened = started == true;
      unawaited(
        LoggerService().record(
          opened ? LogLevel.info : LogLevel.warning,
          opened ? 'download.apk_installer_opened' : 'download.apk_permission_required',
          opened ? '已打开系统安装器' : '需要允许安装应用，已打开系统设置',
          module: '下载',
          taskId: task.taskId,
        ),
      );
      if (!opened && mounted) {
        await showFeedbackDialog(
          context,
          '请在系统设置中允许 Sena Repo 安装未知应用，返回后再次点击「安装」。',
          title: '需要安装权限',
        );
      }
    } catch (error) {
      final code = error is PlatformException ? error.code : 'INSTALL_ERROR';
      unawaited(
        LoggerService().record(
          LogLevel.warning,
          'download.apk_install_failed',
          '无法打开游戏安装包',
          module: '下载',
          taskId: task.taskId,
          fields: {'reason': code},
        ),
      );
      if (mounted) {
        await showFeedbackDialog(
          context,
          code == 'APK_UNAVAILABLE'
              ? '安装包不存在或无法读取，请检查文件是否已移动或删除。'
              : '无法打开系统安装器，请使用文件管理器打开已下载的 APK。',
          title: '无法安装',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) => FilledButton.icon(
    onPressed: _opening ? null : _install,
    icon: Icon(Icons.install_mobile, size: widget.style == null ? 18 : 16),
    label: Text('安装', style: widget.style == null ? null : const TextStyle(fontSize: 12)),
    style: widget.style,
  );
}
