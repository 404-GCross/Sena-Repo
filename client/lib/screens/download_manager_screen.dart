/// Download manager — view active and completed downloads.
library;

import "dart:async";

import "dart:io" show Platform;

import "package:flutter/material.dart";
import '../widgets/feedback_dialog.dart';
import "package:flutter/services.dart";



import "../services/download_service.dart";
import "../services/file_open_service.dart";
import "../services/shortcut_service.dart";
import '../widgets/installed_game_actions.dart';
import "../widgets/empty_state.dart";
import "../utils/theme_utils.dart";
import "../widgets/app_shell.dart";

class DownloadManagerScreen extends StatefulWidget {
  const DownloadManagerScreen({super.key});

  @override
  State<DownloadManagerScreen> createState() => _DownloadManagerScreenState();
}

class _DownloadManagerScreenState extends State<DownloadManagerScreen> {
  final _executables = Expando<Future<List<String>>>();
  List<DownloadTask> _tasks = [];
  StreamSubscription? _sub;
  final _pwdCtrls = <int, TextEditingController>{};
  final _expanded = <String>{};

  @override
  void initState() {
    super.initState();
    _tasks = DownloadService().currentTasks;
    _sub = DownloadService().tasks.listen((t) {
      if (mounted) setState(() => _tasks = t);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeCount = _tasks.where((t) => t.state.unfinished).length;
    final failedCount = _tasks.where((t) => t.status == "failed").length;
    final doneCount = _tasks.where((t) => t.status == "done").length;
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: AppBackdrop(
        child: Column(
          children: [
            const AppPageHeader(
              showBack: true,
              leading: Icon(Icons.download_outlined, size: 26),
              title: "下载管理",
              subtitle: "查看下载、解压、失败重试和安装后操作",
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final cardWidth = constraints.maxWidth >= 720
                      ? (constraints.maxWidth - 24) / 4
                      : (constraints.maxWidth - 12) / 2;
                  return Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      SizedBox(
                        width: cardWidth,
                        child: AppMetricCard(
                          label: "全部任务",
                          value: "${_tasks.length}",
                          icon: Icons.queue,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      SizedBox(
                        width: cardWidth,
                        child: AppMetricCard(
                          label: "进行中",
                          value: "$activeCount",
                          icon: Icons.sync,
                          color: Colors.blue,
                        ),
                      ),
                      SizedBox(
                        width: cardWidth,
                        child: AppMetricCard(
                          label: "失败",
                          value: "$failedCount",
                          icon: Icons.error_outline,
                          color: failedCount > 0 ? Colors.red : Colors.grey,
                        ),
                      ),
                      SizedBox(
                        width: cardWidth,
                        child: AppMetricCard(
                          label: "已完成",
                          value: "$doneCount",
                          icon: Icons.check_circle_outline,
                          color: Colors.green,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: AppSurface(
                  padding: EdgeInsets.zero,
                  child: _tasks.isEmpty
                      ? const EmptyState(
                          icon: Icons.download_outlined, title: "暂无下载任务")
                      : ListView.builder(
                          padding: const EdgeInsets.all(14),
                          itemCount: _tasks.length,
                          itemBuilder: (_, i) => _taskCard(_tasks[i]),
                        ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskCard(DownloadTask t) {
    return AppSurface(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 560;
          final actions = _taskActions(t, compact: compact);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _statusIcon(t.status),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      t.fileName,
                      maxLines: compact ? 2 : 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.bodyMedium.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (!compact && actions != null) ...[
                    const SizedBox(width: 8),
                    actions,
                  ],
                ],
              ),
              if (compact && actions != null) ...[
                const SizedBox(height: 8),
                actions,
              ],
              const SizedBox(height: 4),
              Text(
                "${t.companyName}/${t.gameName}",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppText.label.copyWith(color: hintColor(context)),
              ),
              if (_isActiveTask(t)) _progressSection(t, compact: compact),
              if (t.engine.isNotEmpty) _details(t),
              if (t.status == "done" && t.outputPath != null)
                _completedSection(t),
              if (t.error != null) _errorSection(t.error!),
            ],
          );
        },
      ),
    );
  }

  bool _isActiveTask(DownloadTask t) =>
      t.state.transferring ||
      t.status == "paused" ||
      t.status == "extracting";

  Widget _details(DownloadTask task) {
    final expanded = _expanded.contains(task.taskId);
    final caption = AppText.caption.copyWith(color: hintColor(context));
    final source = task.sourceType == 'openlist' ? 'OpenList' : 'Sena 本地文件';
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      TextButton.icon(
        onPressed: () => setState(() {
          if (expanded) {
            _expanded.remove(task.taskId);
          } else {
            _expanded.add(task.taskId);
          }
        }),
        icon: Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 17),
        label: Text('下载详情 · ${task.engine}', style: AppText.caption),
        style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
      ),
      if (expanded)
        Wrap(spacing: 18, runSpacing: 6, children: [
          Text('$source · ${task.protocol}', style: caption),
          Text('当前连接 ${task.connections ?? '未知'} · 上限 ${task.maxConnections}', style: caption),
          Text(task.supportsResume ? '强 ETag · 支持续传' : '单次传输 · 不支持断点续传', style: caption),
          if (task.digestVerified) Text('SHA-256 校验通过', style: caption),
          if (task.averageSpeed > 0) Text('平均 ${_formatSpeed(task.averageSpeed)}', style: caption),
          Text('传输用时 ${downloadDuration(task.elapsed)}', style: caption),
          Text('重试 ${task.retryCount} 次 · 刷新链接 ${task.refreshCount} 次', style: caption),
        ]),
    ]);
  }

  Widget? _taskActions(DownloadTask t, {required bool compact}) {
    if (t.state.transferring || t.state == DownloadStatus.extracting) {
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (t.state.transferring)
            TextButton(
              onPressed: () => DownloadService().pauseTask(t),
              child: const Text("暂停", style: TextStyle(fontSize: 12)),
            ),
          TextButton(
            onPressed: () => DownloadService().cancelTask(t),
            child: Text(
              "取消",
              style: AppText.label.copyWith(color: Colors.red),
            ),
          ),
        ],
      );
    }
    if (t.status == "paused") {
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          FilledButton(
            onPressed: () => DownloadService().resumeTask(t),
            style: _smallFilledButtonStyle(),
            child: const Text("继续", style: TextStyle(fontSize: 12)),
          ),
          TextButton(
            onPressed: () => DownloadService().cancelTask(t),
            child: Text(
              "取消",
              style: AppText.label.copyWith(color: Colors.red),
            ),
          ),
        ],
      );
    }
    if (t.status == "pending") {
      return TextButton(
        onPressed: () => DownloadService().cancelTask(t),
        child: Text(
          "取消",
          style: AppText.label.copyWith(color: Colors.red),
        ),
      );
    }
    if (t.status == "failed") {
      if (t.needsPassword) {
        return Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 6,
          children: [
            SizedBox(
              width: compact ? 150 : 130,
              height: 32,
              child: TextField(
                controller: _pwdCtrls.putIfAbsent(
                  t.versionId,
                  () => TextEditingController(),
                ),
                obscureText: true,
                style: const TextStyle(fontSize: 12),
                decoration: const InputDecoration(
                  hintText: "解压密码",
                  isDense: true,
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
              ),
            ),
            FilledButton(
              onPressed: () {
                final pwd = (_pwdCtrls[t.versionId]?.text ?? "").trim();
                if (pwd.isNotEmpty) {
                  DownloadService().retryWithPassword(t, pwd);
                }
              },
              style: _smallFilledButtonStyle(horizontal: 10),
              child: const Text("带密码重试", style: TextStyle(fontSize: 12)),
            ),
            FilledButton(
              onPressed: () => DownloadService().retryTask(t),
              style: _smallFilledButtonStyle(horizontal: 10),
              child: const Text("无密码重试", style: TextStyle(fontSize: 12)),
            ),
            IconButton(
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => DownloadService().removeTask(t),
              visualDensity: VisualDensity.compact,
            ),
          ],
        );
      }
      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 6,
        children: [
          FilledButton(
            onPressed: () => DownloadService().retryTask(t),
            style: _smallFilledButtonStyle(),
            child: const Text("重试", style: TextStyle(fontSize: 12)),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            onPressed: () => DownloadService().removeTask(t),
            visualDensity: VisualDensity.compact,
          ),
        ],
      );
    }
    if (t.status == "done" || t.status == "cancelled") {
      return IconButton(
        icon: const Icon(Icons.close, size: 18),
        onPressed: () => DownloadService().removeTask(t),
        visualDensity: VisualDensity.compact,
      );
    }
    return null;
  }

  ButtonStyle _smallFilledButtonStyle({double horizontal = 12}) {
    return FilledButton.styleFrom(
      padding: EdgeInsets.symmetric(horizontal: horizontal, vertical: 4),
    );
  }

  Widget _progressSection(DownloadTask t, {required bool compact}) {
    final statusText = t.status == "extracting"
        ? "解压中..."
        : t.totalBytes > 0
            ? "${(t.progress * 100).toStringAsFixed(0)}% · ${_fmtSize(t.checkedBytes ?? t.receivedBytes)} / ${_fmtSize(t.totalBytes)}"
            : t.receivedBytes > 0
                ? "已下载 ${_fmtSize(t.receivedBytes)}"
                : t.headersReceived
                    ? "已连接，等待数据..."
                    : "正在连接...";
    final trailingText = t.status == "downloading" && t.speedBytesPerSecond > 0
        ? [_formatSpeed(t.speedBytesPerSecond), if (t.eta != null) '剩余 ${t.eta}'].join(' · ')
        : t.status == "paused"
            ? "已暂停"
            : null;
    final trailingColor = t.status == "paused" ? Colors.orange[300] : null;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: t.totalBytes > 0 ? t.progress : null,
              minHeight: compact ? 6 : 4,
              backgroundColor: cardBorder(context),
              color: t.status == "paused" ? Colors.orange : null,
            ),
          ),
          const SizedBox(height: 6),
          if (t.activity != null) Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(t.activity!, style: AppText.caption.copyWith(color:
                t.idleSeconds >= 10 || t.state == DownloadStatus.retrying ? Colors.orange : hintColor(context))),
          ),
          if (compact)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  statusText,
                  style: AppText.caption.copyWith(color: hintColor(context)),
                ),
                if (trailingText != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    trailingText,
                    style: AppText.caption.copyWith(
                      color: trailingColor ?? hintColor(context),
                    ),
                  ),
                ],
              ],
            )
          else
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    statusText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.caption.copyWith(color: hintColor(context)),
                  ),
                ),
                if (trailingText != null) ...[
                  const SizedBox(width: 12),
                  Text(
                    trailingText,
                    style: AppText.caption.copyWith(
                      color: trailingColor ?? hintColor(context),
                    ),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _completedSection(DownloadTask t) {
    if (t.isApk) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Icon(Icons.android, size: 16, color: Colors.green[300]),
            Text(
              "APK 就绪",
              style: AppText.caption.copyWith(color: Colors.green[300]),
            ),
            FilledButton.icon(
              onPressed: () => _installApk(t.outputPath!),
              icon: const Icon(Icons.install_mobile, size: 16),
              label: const Text("安装", style: TextStyle(fontSize: 12)),
              style: _smallFilledButtonStyle(),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            Platform.isAndroid ? "已下载: ${t.outputPath}" : "已解压到: ${t.outputPath}",
            style: AppText.caption.copyWith(color: hintColor(context)),
          ),
          if (!Platform.isAndroid) ...[
            const SizedBox(height: 6),
            FutureBuilder<List<String>>(
              key: ValueKey(t.taskId),
              future: Platform.isMacOS
                  ? null
                  : (_executables[t] ??= ShortcutService.findAllExecutables(t.outputPath!, gameName: t.gameName)),
              builder: (_, snapshot) {
                final exes = snapshot.data ?? const <String>[];
                final exeCount = exes.length > 1 ? " (${exes.length}个)" : "";
                return Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _openTargetFolder(t.outputPath!),
                      icon: const Icon(Icons.folder_open, size: 14),
                      label: const Text(
                        "打开文件夹",
                        style: TextStyle(fontSize: 11),
                      ),
                      style: _smallOutlinedButtonStyle(),
                    ),
                    if (exes.isNotEmpty) ...[
                      OutlinedButton.icon(
                        onPressed: () => InstalledGameActions(context, t).addToSteam(),
                        icon: const Icon(Icons.gamepad, size: 14),
                        label: Text(
                          "添加到 Steam$exeCount",
                          style: const TextStyle(fontSize: 11),
                        ),
                        style: _smallOutlinedButtonStyle(),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => InstalledGameActions(context, t).createShortcut(),
                        icon: const Icon(Icons.desktop_windows, size: 14),
                        label: const Text(
                          "快捷方式",
                          style: TextStyle(fontSize: 11),
                        ),
                        style: _smallOutlinedButtonStyle(),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  ButtonStyle _smallOutlinedButtonStyle() {
    return OutlinedButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      minimumSize: Size.zero,
    );
  }

  Widget _errorSection(String error) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.red.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.red.withValues(alpha: 0.18)),
      ),
      child: Text(
        error,
        style: AppText.caption.copyWith(color: Colors.red[300]),
      ),
    );
  }

  Future<void> _openTargetFolder(String path) async {
    try {
      final ok = await FileOpenService.openTargetFolder(path);
      if (!ok) _toast("无法打开目标文件夹");
    } catch (e) {
      _toast("无法打开目标文件夹: $e");
    }
  }

  Future<void> _toast(String msg) => mounted ? showFeedbackDialog(context, msg) : Future.value();

  String _fmtSize(int bytes) {
    if (bytes < 1024) return "$bytes B";
    if (bytes < 1048576) return "${(bytes / 1024).toStringAsFixed(1)} KB";
    if (bytes < 1073741824) return "${(bytes / 1048576).toStringAsFixed(1)} MB";
    return "${(bytes / 1073741824).toStringAsFixed(1)} GB";
  }

  static const _installChannel = MethodChannel("com.github.senarepo/installer");

  Future<void> _installApk(String filePath) async {
    try {
      await _installChannel.invokeMethod("installApk", {"filePath": filePath});
    } catch (e) {
      _toast("安装失败: $e");
    }
  }

  String _formatSpeed(int bytesPerSec) {
    if (bytesPerSec <= 0) return "";
    if (bytesPerSec < 1024) return "$bytesPerSec B/s";
    if (bytesPerSec < 1048576) {
      return "${(bytesPerSec / 1024).toStringAsFixed(1)} KB/s";
    }
    return "${(bytesPerSec / 1048576).toStringAsFixed(1)} MB/s";
  }

  Widget _statusIcon(String status) {
    switch (status) {
      case "pending":
        return Icon(Icons.schedule, size: 22, color: hintColor(context));
      case "downloading":
      case "retrying":
        return SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            valueColor: AlwaysStoppedAnimation(Colors.blue[300]),
          ),
        );
      case "extracting":
        return Icon(Icons.folder_zip, size: 22, color: Colors.orange[300]);
      case "paused":
        return Icon(Icons.pause_circle, size: 22, color: Colors.orange[300]);
      case "done":
        return Icon(Icons.check_circle, size: 22, color: Colors.green[300]);
      case "failed":
        return Icon(Icons.error, size: 22, color: Colors.red[300]);
      case "cancelled":
        return Icon(Icons.cancel, size: 22, color: hintColor(context));
      default:
        return Icon(Icons.help, size: 22, color: hintColor(context));
    }
  }
}
