part of '../game_detail_screen.dart';

class GameDownloadProgressDialog extends StatefulWidget {
  final DownloadTask task;
  const GameDownloadProgressDialog({super.key, required this.task});

  @override
  State<GameDownloadProgressDialog> createState() =>
      _DownloadProgressDialogState();
}

class _DownloadProgressDialogState extends State<GameDownloadProgressDialog> {
  late DownloadTask _task;
  StreamSubscription<List<DownloadTask>>? _sub;
  final _pwdCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _task = widget.task;
    _sub = DownloadService().tasks.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _pwdCtrl.dispose();
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: _task.state == DownloadStatus.done && _task.isApk,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(
        children: [
          _statusIcon(),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _task.fileName,
              style: const TextStyle(fontSize: 16),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              "${_task.companyName}/${_task.gameName}",
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.label.copyWith(color: hintColor(context)),
            ),
            const SizedBox(height: 16),
            _buildProgressSection(),
          ],
        ),
      ),
      actions: [
        if (_task.status == "failed")
          _task.needsPassword
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _pwdCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              hintText: "请输入压缩包密码",
                              isDense: true,
                              border: OutlineInputBorder(),
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: () {
                            final pwd = _pwdCtrl.text.trim();
                            if (pwd.isNotEmpty) {
                              DownloadService().retryWithPassword(_task, pwd);
                            }
                          },
                          child: const Text("带密码重试"),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        FilledButton(
                          onPressed: () => DownloadService().retryTask(_task),
                          child: const Text("无密码重试"),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text("关闭"),
                        ),
                      ],
                    ),
                  ],
                )
              : Row(
                  children: [
                    FilledButton(
                      onPressed: () => DownloadService().retryTask(_task),
                      child: const Text("重试"),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text("关闭"),
                    ),
                  ],
                )
        else if (GameApkInstallButton.available(context, _task)) ...[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          GameApkInstallButton(task: _task),
        ] else if (_task.status == "done" || _task.status == "cancelled")
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // PC-only: Steam + Shortcut buttons (Android has no Steam/desktop)
              if (_task.status == "done" &&
                  _task.outputPath != null &&
                  !_task.isApk &&
                  !Platform.isAndroid) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _openTargetFolder(_task.outputPath!),
                      icon: const Icon(Icons.folder_open, size: 16),
                      label: const Text(
                        "打开文件夹",
                        style: TextStyle(fontSize: 12),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                    ),
                    if (!Platform.isMacOS) OutlinedButton.icon(
                      onPressed: () => InstalledGameActions(context, _task).addToSteam(),
                      icon: const Icon(Icons.gamepad, size: 16),
                      label: const Text(
                        "Steam",
                        style: TextStyle(fontSize: 12),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                    ),
                    if (!Platform.isMacOS) OutlinedButton.icon(
                      onPressed: () => InstalledGameActions(context, _task).createShortcut(),
                      icon: const Icon(Icons.desktop_windows, size: 16),
                      label: const Text("快捷方式", style: TextStyle(fontSize: 12)),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text("关闭"),
                ),
              ),
            ],
          ),
        if (_task.status == "paused")
          Wrap(
            children: [
              FilledButton(
                onPressed: () => DownloadService().resumeTask(_task),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                child: const Text("继续下载"),
              ),
              TextButton(
                onPressed: _cancelAndClose,
                child: const Text("取消", style: TextStyle(color: Colors.red)),
              ),
              TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
            ],
          ),
        if (_task.state.transferring || _task.state == DownloadStatus.extracting)
          Row(
            children: [
              TextButton(
                onPressed: () {
                  DownloadService().pauseTask(_task);
                },
                child: const Text("暂停"),
              ),
              TextButton(
                onPressed: _cancelAndClose,
                child: const Text("取消", style: TextStyle(color: Colors.red)),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text("后台运行"),
              ),
            ],
          ),
        if (_task.status == "pending")
          Row(
            children: [
              TextButton(
                onPressed: _cancelAndClose,
                child: const Text("取消", style: TextStyle(color: Colors.red)),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text("后台运行"),
              ),
            ],
          ),
      ],
    );
  }

  void _cancelAndClose() {
    DownloadService().cancelTask(_task);
    Navigator.pop(context);
  }

  Future<void> _openTargetFolder(String path) async {
    try {
      final ok = await FileOpenService.openTargetFolder(path);
      if (!ok && mounted) await _showDialog(context, "提示", "无法打开目标文件夹");
    } catch (e) {
      if (mounted) await _showDialog(context, "提示", "无法打开目标文件夹: $e");
    }
  }

  Widget _statusIcon() {
    switch (_task.status) {
      case "downloading":
      case "retrying":
        return SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            valueColor: AlwaysStoppedAnimation(Colors.blue[300]),
          ),
        );
      case "extracting":
        return Icon(Icons.folder_zip, size: 24, color: Colors.orange[300]);
      case "done":
        return Icon(Icons.check_circle, size: 24, color: Colors.green[300]);
      case "failed":
        return Icon(Icons.error, size: 24, color: Colors.red[300]);
      default:
        return Icon(Icons.download, size: 24, color: subTextColor(context));
    }
  }

  String _formatSpeed(int bytesPerSec) {
    if (bytesPerSec <= 0) return "下载中...";
    if (bytesPerSec < 1024) return "$bytesPerSec B/s";
    if (bytesPerSec < 1048576) {
      return "${(bytesPerSec / 1024).toStringAsFixed(1)} KB/s";
    }
    return "${(bytesPerSec / 1048576).toStringAsFixed(1)} MB/s";
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return "$bytes B";
    if (bytes < 1048576) return "${(bytes / 1024).toStringAsFixed(1)} KB";
    if (bytes < 1073741824) return "${(bytes / 1048576).toStringAsFixed(1)} MB";
    return "${(bytes / 1073741824).toStringAsFixed(1)} GB";
  }

  String _downloadProgressLabel() {
    if (_task.checkedBytes != null) return '校验 ${(100 * _task.progress).toStringAsFixed(0)}%';
    if (_task.totalBytes > 0) {
      return "${(_task.progress * 100).toStringAsFixed(0)}%";
    }
    if (_task.receivedBytes > 0) {
      return "已下载 ${_formatBytes(_task.receivedBytes)}";
    }
    if (_task.headersReceived) {
      return "已连接，等待数据...";
    }
    return "正在连接...";
  }

  Widget _buildProgressSection() {
    switch (_task.status) {
      case "downloading":
      case "retrying":
        return Column(
          children: [
            ClipRRect(
              borderRadius: const BorderRadius.all(Radius.circular(4)),
              child: LinearProgressIndicator(
                value: _task.totalBytes > 0 ? _task.progress : null,
                minHeight: 8,
                backgroundColor: cardBorder(context),
              ),
            ),
            const SizedBox(height: 8),
            if (_task.activity != null) Text(_task.activity!, style: AppText.bodySmall),
            if (_task.eta != null) Text('预计剩余 ${_task.eta}', style: AppText.bodySmall),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  _downloadProgressLabel(),
                  style: AppText.bodyMedium.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  _task.speedBytesPerSecond <= 0 && _task.activity != null ? '' : _formatSpeed(_task.speedBytesPerSecond),
                  style: AppText.bodySmall.copyWith(
                    color: subTextColor(context),
                  ),
                ),
              ],
            ),
          ],
        );
      case "pending":
        return Row(
          children: [
            Icon(Icons.schedule, color: subTextColor(context), size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                "等待下载队列...",
                style: AppText.bodyMedium.copyWith(
                  color: subTextColor(context),
                ),
              ),
            ),
          ],
        );
      case "extracting":
        return Row(
          children: [
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Text(
              "正在解压...",
              style: AppText.bodyMedium.copyWith(color: Colors.orange[300]),
            ),
          ],
        );
      case "done":
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.check_circle, color: Colors.green[300], size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _task.isApk ? 'APK 下载完成' : '下载并解压完成',
                    style: AppText.body.copyWith(color: Colors.green[300]),
                  ),
                ),
              ],
            ),
            if (_task.outputPath != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cardBg(context),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  _task.outputPath!,
                  style: AppText.label.copyWith(
                    color: subTextColor(context),
                    fontFamily: "monospace",
                  ),
                ),
              ),
            ],
          ],
        );
      case "paused":
        return Row(
          children: [
            Icon(Icons.pause_circle, color: Colors.orange[300], size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _task.error ?? "${(_task.progress * 100).toStringAsFixed(0)}% · 已暂停",
                style: AppText.bodyMedium.copyWith(color: Colors.orange[300]),
              ),
            ),
          ],
        );
      case "failed":
        return Row(
          children: [
            Icon(Icons.error, color: Colors.red[300], size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _task.error ?? "下载失败",
                style: AppText.bodySmall.copyWith(color: Colors.red[300]),
              ),
            ),
          ],
        );
      case "cancelled":
        return Row(
          children: [
            Icon(Icons.cancel, color: subTextColor(context), size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                "已取消",
                style: AppText.bodySmall.copyWith(color: subTextColor(context)),
              ),
            ),
          ],
        );
      default:
        return Row(
          children: [
            Icon(Icons.download, color: subTextColor(context), size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                "准备下载...",
                style: AppText.bodySmall.copyWith(color: subTextColor(context)),
              ),
            ),
          ],
        );
    }
  }
}
