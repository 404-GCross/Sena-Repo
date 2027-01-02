/// Download service — bundled aria2 download with Dart fallback + 7z extraction.
/// Windows: 7z.exe + 7z.dll (x64, full format support incl. RAR)
/// Linux:   7zz (standalone x64)
///
/// Flow: download(tmp) → validate(disk size) → extract
library;

import "dart:async";
import "dart:convert";
import "dart:io";
import "dart:math";
import "dart:typed_data";
import 'package:crypto/crypto.dart';

import "package:flutter/services.dart" show MethodChannel, rootBundle;
import "../models/log_models.dart";
import '../models/patch_progress.dart';
import "../services/logger_service.dart";
import "logged_http.dart" as http;
import "package:path_provider/path_provider.dart";
import "package:shared_preferences/shared_preferences.dart";

import "package:permission_handler/permission_handler.dart";
import "api_client.dart" show ApiClient, tokenForServer, userIdForServer;
import 'api_response_utils.dart' show ApiResponseException, tryDecodeJsonMap;
import "server_origin.dart";
import "download_origin.dart";
import 'download_layout.dart';
import "tls_policy.dart";
import "archive_safety.dart";
import "download_tool_policy.dart";
import "notification_service.dart";
import 'download/aria2_checkpoint.dart';
import 'download/task_processes.dart';

part 'download/queue.dart';
part 'download/task.dart';
part 'download/archive.dart';
part 'download/tools.dart';
part 'download/aria2.dart';
part 'download/openlist.dart';
part 'download/parallel.dart';
part 'download/http.dart';
part 'download/transfer.dart';
part 'download/probe.dart';
part 'download/bandwidth.dart';
part 'download/integrity.dart';
part 'download/game_install.dart';
part 'download/patch_install.dart';

const _maxRetries = 3;
const _retryDelays = [2, 5, 15];
const _downloadConnectTimeout = Duration(seconds: 20);
const _downloadIdleTimeout = Duration(seconds: 45);
const _downloadUserAgent = "Sena-Repo Downloader";
const _browserDownloadUserAgent =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36";
const _parallelDownloadMinSize = 32 * 1024 * 1024;
const _parallelDownloadMinPartSize = 8 * 1024 * 1024;
const _parallelDownloadMaxParts = 8;

class DownloadService {
  static final DownloadService _instance = DownloadService._();
  factory DownloadService() => _instance;
  DownloadService._() {
    _ready = _restoreTasks();
  }
  late final Future<void> _ready;
  Future<void> _writes = Future.value();
  Future<void> _installWrites = Future.value();

  Future<void> _publishInstall(Future<void> Function() write) {
    final result = _installWrites.then((_) => write());
    _installWrites = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static const _foregroundChannel = MethodChannel("com.github.senarepo/foreground");
  static const _storageChannel = MethodChannel("com.github.senarepo/storage");

  bool _foreground = false;
  Future<void> _foregroundChanges = Future.value();

  void _setForeground(bool active) {
    if (!Platform.isAndroid || _foreground == active) return;
    _foreground = active;
    _foregroundChanges = _foregroundChanges.then((_) async {
      try {
        await _foregroundChannel.invokeMethod(active ? 'start' : 'stop');
      } catch (error) {
        if (_foreground == active) _foreground = !active;
        LoggerService().warn('Android 下载服务状态同步失败：${error.runtimeType}');
      }
    });
  }

  bool _hasActiveDownloads() => _updatingClient || _runningTasks.isNotEmpty ||
      _tasks.any((task) => task.state.active) || _patchInjections.isNotEmpty;

  Future<bool> readyForClientInstall() async {
    await _ready;
    await _writes;
    // Paused patch jobs only have in-memory recovery state.
    return !_hasActiveDownloads() && !_pausedPatches.values.any((p) => _ownsSession(p.task));
  }

  bool _updatingClient = false;
  final _updateRate = _Bandwidth();

  Future<void> withUpdateBandwidth(Future<void> Function(Future<void> Function(int) throttle) transfer,
      bool Function() stopped) async {
    await downloadSpeedLimitKbps;
    if (_updatingClient) throw StateError('客户端更新包正在下载');
    _updatingClient = true;
    _onDownloadStarted();
    try {
      await transfer((bytes) => _updateRate.consume(bytes, () => stopped() ? 0 : _transferBudget));
    } finally {
      _updatingClient = false;
      _onDownloadEnded();
    }
  }

  void _onDownloadStarted() => _setForeground(true);

  void _onDownloadEnded() {
    if (!_hasActiveDownloads()) _setForeground(false);
  }

  Future<void> get ready => _ready;

  final List<DownloadTask> _tasks = [];
  final Set<DownloadTask> _runningTasks = <DownloadTask>{};
  final _controller = StreamController<List<DownloadTask>>.broadcast();
  int? _maxConcurrentDownloads;
  int? _downloadSpeedLimitKbps;
  bool _schedulingDownloads = false;
  final _transfers = <DownloadTask>{};
  final _sourceLimits = <String, (int, DateTime)>{};
  Future<bool> Function(DownloadTask task, String reason)? confirmRestart;
  Future<void> _dialogs = Future.value();

  final _patchInjections = <String, DownloadTask>{};
  final _pausedPatches = <String, _PausedPatch>{};

  void cancelPatchInjection(String appId) {
    final paused = _pausedPatches[appId];
    if (paused != null && _ownsSession(paused.task)) {
      _pausedPatches.remove(appId);
      unawaited(_discardPatchFiles(paused.file));
    }
    final task = _patchInjections[appId];
    if (task == null || task.state == DownloadStatus.done) return;
    task.state = DownloadStatus.cancelled;
    task.error = '已取消';
    _closeTaskClients(task);
    _emit();
  }

  void pausePatchInjection(String appId) {
    final task = _patchInjections[appId];
    if (task == null || task.state == DownloadStatus.done || _stopped(task)) return;
    task.state = DownloadStatus.paused;
    _closeTaskClients(task);
    _emit();
  }

  Stream<List<DownloadTask>> get tasks => _controller.stream;
  List<DownloadTask> get currentTasks =>
      List.unmodifiable(_tasks.where((task) => task.serverBaseUrl != null && _ownsSession(task)));

  // ── download directory ──

  String? _downloadDir;
  Future<String> get downloadDir async {
    if (_downloadDir != null) return _downloadDir!;
    final prefs = await SharedPreferences.getInstance();
    _downloadDir =
        prefs.getString("local_download_dir") ??
        "${(await getApplicationSupportDirectory()).path}/downloads";
    await Directory(_downloadDir!).create(recursive: true);
    return _downloadDir!;
  }

  Future<int?> _availableBytes(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _storageChannel.invokeMethod<int>("freeBytes", {"path": path});
    } catch (_) {
      return null;
    }
  }

  void _logTaskEvent(
    String event,
    String message,
    DownloadTask task, {
    Map<String, Object?> fields = const {},
    LogLevel level = LogLevel.info,
    LogContext? origin,
  }) {
    unawaited(
      LoggerService().record(
        level,
        event,
        message,
        module: "下载",
        taskId: task.taskId,
        origin: origin,
        fields: {"game": task.gameName, ...fields},
      ),
    );
  }

  String _formatSize(int bytes) {
    if (bytes <= 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return "${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}";
  }

  Future<bool> _ensureFreeSpace(DownloadTask t, String path, int needed) async {
    if (!Platform.isAndroid || needed <= 0) return true;
    final free = await _availableBytes(path);
    if (_stopped(t)) return false;
    if (free == null || free >= needed) return true;
    t.state = DownloadStatus.paused;
    t.error =
        "存储空间不足：需要约 ${_formatSize(needed)}，剩余 ${_formatSize(free)}。"
        "请清理空间或更换下载目录。";
    LoggerService().warn("insufficient space: path=$path needed=$needed free=$free");
    _emit();
    return false;
  }

  int _extractTimeoutSeconds(int bytes) {
    if (bytes <= 0) return 1800;
    final estimated = 900 + (bytes / (1024 * 1024)).round();
    return estimated.clamp(1800, 14400).toInt();
  }

  Future<void> setDownloadDir(String path) async {
    _downloadDir = path;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString("local_download_dir", path);
    await Directory(path).create(recursive: true);
    await LoggerService().record(
      LogLevel.info,
      "download.setting_changed",
      "下载目录已更新",
      module: "下载",
      fields: {"key": "download_dir", "path": path},
    );
  }

  Future<int> get maxConcurrentDownloads async {
    if (_maxConcurrentDownloads != null) return _maxConcurrentDownloads!;
    final prefs = await SharedPreferences.getInstance();
    _maxConcurrentDownloads = (prefs.getInt("max_concurrent_downloads") ?? 3).clamp(1, 10).toInt();
    return _maxConcurrentDownloads!;
  }

  Future<void> setMaxConcurrentDownloads(int value) async {
    final normalized = value.clamp(1, 10).toInt();
    _maxConcurrentDownloads = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt("max_concurrent_downloads", normalized);
    _scheduleDownloads();
    await LoggerService().record(
      LogLevel.info,
      "download.setting_changed",
      "并发下载数已更新",
      module: "下载",
      fields: {"key": "max_concurrent_downloads", "value": normalized},
    );
  }

  Future<int> get downloadSpeedLimitKbps async {
    if (_downloadSpeedLimitKbps != null) return _downloadSpeedLimitKbps!;
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt("download_speed_limit_kbps") ?? 0;
    _downloadSpeedLimitKbps = saved < 0 ? 0 : saved;
    return _downloadSpeedLimitKbps!;
  }

  Future<void> setDownloadSpeedLimitKbps(int value) async {
    _downloadSpeedLimitKbps = value < 0 ? 0 : value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt("download_speed_limit_kbps", _downloadSpeedLimitKbps!);
    await LoggerService().record(
      LogLevel.info,
      "download.setting_changed",
      "下载限速已更新",
      module: "下载",
      fields: {"key": "speed_limit_kbps", "value": _downloadSpeedLimitKbps},
    );
  }

  Future<void> _scheduleDownloads() async {
    if (_schedulingDownloads) return;
    _schedulingDownloads = true;
    try {
      final maxActive = await maxConcurrentDownloads;
      while (_runningTasks.length < maxActive) {
        DownloadTask? next;
        for (final task in _tasks) {
          if (task.state == DownloadStatus.pending && !_runningTasks.contains(task)) {
            next = task;
            break;
          }
        }
        if (next == null) break;
        _runningTasks.add(next);
        _run(next);
      }
    } finally {
      _schedulingDownloads = false;
    }
  }

  // ── storage permission (Android) ──

  bool needsStoragePermission(String path) {
    if (!Platform.isAndroid) return false;
    final extPaths = ["/storage/emulated/0/", "/sdcard/", "/mnt/sdcard/"];
    return extPaths.any((p) => path.startsWith(p));
  }

  Future<bool> checkStoragePermissionGranted() async {
    if (!Platform.isAndroid) return true;
    return await Permission.manageExternalStorage.isGranted;
  }

  Future<void> openStoragePermissionSettings() async {
    if (!Platform.isAndroid) return;
    await Permission.manageExternalStorage.request();
  }

  // ── Patch download (reuses the same pipeline as game downloads) ──

  final _preparedPatches = <String, String>{};

  Future<void> _discardPatchFiles(File tmp) async {
    await _deleteFileQuietly(tmp.path);
    await _deleteParallelDownloadState(tmp);
    await _deleteAria2ControlFile(tmp);
  }

  /// Download a patch file to temp, extract to installDir, return (error, outputDir) tuple.
  /// Patch injection can be cancelled/paused via [cancelPatchInjection]/[pausePatchInjection].
  Future<(String?, String?)> downloadPatch({
    String? taskId,
    required String appId,
    required String downloadUrl,
    required String patchFilename,
    required String installDir,
    String? patchDir,
    String? targetDir,
    String? patchLookupKey,
    String sourceType = "local",
    int expiresAt = 0,
    String? serverBaseUrl,
    String expectedSha256 = '',
    Future<void> Function(String digest, List<String> files)? inspectOnly,
    void Function(PatchProgress)? onProgress,
  }) => _installPatch(
    taskId: taskId,
    appId: appId,
    downloadUrl: downloadUrl,
    patchFilename: patchFilename,
    installDir: installDir,
    patchDir: patchDir,
    targetDir: targetDir,
    patchLookupKey: patchLookupKey,
    sourceType: sourceType,
    expiresAt: expiresAt,
    serverBaseUrl: serverBaseUrl,
    expectedSha256: expectedSha256,
    inspectOnly: inspectOnly,
    onProgress: onProgress,
  );

  DownloadTask startDownload({
    required String serverBaseUrl,
    required String? authToken,
    required int? authUserId,
    required int gameId,
    required int versionId,
    required String fileName,
    required String downloadUrl,
    int expiresAt = 0,
    required String gameName,
    required String companyName,
    String sourceType = "local",
    String? targetDir,
    String? installRelative,
    String? coverUrl,
    String? bgUrl,
    String? extractPassword,
    int expectedBytes = 0,
    String? expectedSha256,
  }) {
    final task =
        DownloadTask(
            gameId: gameId,
            versionId: versionId,
            fileName: fileName,
            downloadUrl: downloadUrl,
            expiresAt: expiresAt,
            expectedSha256: expectedSha256,
            serverBaseUrl: serverOrigin(serverBaseUrl),
            authUserId: authUserId,
            gameName: gameName,
            companyName: companyName,
            sourceType: sourceType,
            targetDir: targetDir,
            installRelative: installRelative,
          )
          ..authToken = authToken
          ..expectedBytes = expectedBytes
          ..coverUrl = coverUrl
          ..bgUrl = bgUrl
          ..extractPassword = extractPassword;
    task.headersReceived = false;
    unawaited(NotificationService().ensurePermission());
    _tasks.insert(0, task);
    _logTaskEvent(
      'download.queued',
      '已加入下载队列',
      task,
      fields: {'version_id': versionId, 'source': sourceType},
    );
    _emit();
    _scheduleDownloads();
    return task;
  }

  void pauseTask(DownloadTask task) async {
    if (task.state == DownloadStatus.downloading || task.state == DownloadStatus.retrying) {
      _closeTaskClients(task);
      task.state = DownloadStatus.paused;
      NotificationService().cancel(task.notificationId);
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.paused", "已暂停下载", task);
    } else if (task.state == DownloadStatus.extracting) {
      task.processes.stop();
      task.state = DownloadStatus.paused;
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.paused", "已暂停解压", task);
    }
  }

  void resumeTask(DownloadTask task) async {
    if (task.state == DownloadStatus.paused) {
      if (_runningTasks.contains(task)) {
        task._resumeRequested = true;
        return;
      }
      task.error = null;
      task.state = DownloadStatus.pending;
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.resumed", "已继续下载", task);
    }
  }

  Future<void> retryTask(DownloadTask task) async {
    if (task.state == DownloadStatus.failed) {
      if (_isContentCorruptError(task.error ?? "")) {
        // Keeping a corrupt archive would make "retry" extract the same bad
        // bytes forever. Force a fresh download for content errors only.
        LoggerService().info(
          "retry: discarding corrupt archive for game=${task.gameId} "
          "version=${task.versionId}",
        );
        await _cleanupTemp(task);
        task.receivedBytes = 0;
        task.totalBytes = 0;
        task.progress = 0;
        task.outputPath = null;
        task.isApk = false;
      }
      await refreshPasswordFromServer(task);
      if (task.state != DownloadStatus.failed) return;
      task.state = DownloadStatus.pending;
      task.error = null;
      task.needsPassword = false;
      task.headersReceived = false;
      task._triedPresetPassword = false;
      task.progress = task.totalBytes > 0 ? task.receivedBytes / task.totalBytes : 0;
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.retried", "已重试下载", task);
    }
  }

  Future<void> refreshPasswordFromServer(DownloadTask task) async {
    final base = task.serverBaseUrl;
    if (base == null || base.isEmpty || !_ownsSession(task)) return;
    try {
      final resp = await http.get(
        Uri.parse("$base/api/games/${task.gameId}"),
        headers: _downloadAuthHeaders(task),
      );
      if (resp.statusCode != 200) return;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final versions = (data["versions"] as List?) ?? const [];
      for (final version in versions) {
        if (version is Map && version["id"] == task.versionId) {
          final password = (version["extract_password"] ?? "").toString().trim();
          if (password.isNotEmpty && password != task.extractPassword) {
            task.extractPassword = password;
            task._triedPresetPassword = false;
            await _saveTasks();
          }
          return;
        }
      }
    } catch (_) {}
  }

  void retryWithPassword(DownloadTask task, String password) {
    if (task.state == DownloadStatus.failed && task.needsPassword && _runningTasks.add(task)) {
      task.extractPassword = password.trim();
      task.state = DownloadStatus.extracting;
      task.error = null;
      task.needsPassword = false;
      _emit();
      _saveTasks();
      unawaited(_runWithPassword(task, password).whenComplete(() => _releaseWorker(task)));
    }
  }

  void cancelTask(DownloadTask task) {
    if (task.state == DownloadStatus.downloading ||
        task.state == DownloadStatus.pending ||
        task.state == DownloadStatus.retrying ||
        task.state == DownloadStatus.extracting ||
        task.state == DownloadStatus.paused) {
      _closeTaskClients(task);
      task.state = DownloadStatus.cancelled;
      task.error = "已取消";
      NotificationService().cancel(task.notificationId);
      _emit();
      if (!_runningTasks.contains(task)) unawaited(_cleanupTemp(task));
      _scheduleDownloads();
      _logTaskEvent("download.cancelled", "已取消下载", task);
    } else if (task.state == DownloadStatus.failed) {
      task.state = DownloadStatus.cancelled;
      NotificationService().cancel(task.notificationId);
      _emit();
      _cleanupTemp(task);
      _logTaskEvent("download.cancelled", "已取消失败任务", task);
    }
  }

  void removeTask(DownloadTask task) {
    cancelTask(task);
    _tasks.remove(task);
    _emit();
    _logTaskEvent("download.removed", "已移除下载任务", task);
  }

  String? _sevenZipPath;
  String? _extractorProbeOk;
  String? _extractorFailure;
  String? _aria2Path;
  String? _ariaCa;
  Future<String?>? _ariaSetup;
  bool _userSkippedSetup = false;
  Future<bool> Function()? onSetupNeeded;

  Future<void> _deleteFileQuietly(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  String _safeName(String name) => downloadComponent(name.split(RegExp(r"[/\\]")).last);

  /// ASCII-only temp name: Android 7zz mishandles some non-ASCII paths and the
  /// old name also leaked the display name into logs.
  String _tempArchivePath(String supportDir, DownloadTask t) {
    final dot = t.fileName.lastIndexOf(".");
    final ext = dot > 0 && dot < t.fileName.length - 1
        ? t.fileName.substring(dot + 1).toLowerCase()
        : "bin";
    final safeExt = ext.replaceAll(RegExp(r"[^a-z0-9]"), "");
    return "$supportDir/.tmp_${t.fileKey}.${safeExt.isEmpty ? "bin" : safeExt}";
  }

  Future<void> _cleanupStaleTempFiles() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final active = _tasks.map((t) => _tempArchivePath(dir.path, t)).toSet();
      final cutoff = DateTime.now().subtract(const Duration(days: 3));
      var removed = 0;
      await for (final entity in Directory(dir.path).list()) {
        if (entity is! File) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        if (!name.startsWith(".tmp_")) continue;
        if (active.any((p) => entity.path == p || entity.path.startsWith('$p.'))) continue;
        try {
          final stat = await entity.stat();
          if (stat.modified.isAfter(cutoff)) continue;
          await entity.delete();
          removed++;
        } catch (_) {}
      }
      if (removed > 0) {
        LoggerService().info("removed $removed stale download temp files");
      }
    } catch (e) {
      LoggerService().warn("stale temp cleanup failed: $e");
    }
  }

  Future<String> _taskDir(DownloadTask t) async {
    final target = t.targetDir?.trim() ?? "";
    if (target.isNotEmpty) return target;
    return downloadDir;
  }

  Future<(String, String)> _installLocation(DownloadTask t, String dir) async {
    final legacyLeaf = t.fileName.toLowerCase().endsWith('.apk') || t.gameName.isEmpty
        ? _safeName(t.fileName)
        : downloadComponent(t.gameName, fallback: '_game');
    final relative =
        t.installRelative ??
        '${downloadComponent(t.companyName, fallback: '_unknown')}/$legacyLeaf';
    final parts = safeArchiveRelativePath(relative).split('/');
    await Directory(dir).create(recursive: true);
    final tree = await SafeFileTree.open(dir);
    final parent = parts.take(parts.length - 1).join('/');
    if (parent.isNotEmpty) await tree.ensureDirectory(parent);
    await tree.checkedPath(relative);
    return (parent.isEmpty ? tree.root : await tree.checkedPath(parent), parts.last);
  }

  bool _stopped(DownloadTask t) => t._cancelled || t.state == DownloadStatus.paused;

  void _trackTaskClient(DownloadTask t, http.Client client) {
    t._clients.add(client);
  }

  void _untrackTaskClient(DownloadTask t, http.Client client) {
    t._clients.remove(client);
  }

  void _closeTaskClients(DownloadTask t) {
    for (final client in List<http.Client>.from(t._clients)) {
      try {
        client.close();
      } catch (_) {}
    }
    t._clients.clear();
    t.processes.stop();
  }

  void _setStatus(DownloadTask t, DownloadStatus s) {
    t.state = s;
    _emit();
  }

  Future<void> _cleanupTemp(DownloadTask t) async {
    try {
      final supportDir = (await getApplicationSupportDirectory()).path;
      final tmp = File(_tempArchivePath(supportDir, t));
      try {
        await tmp.delete();
      } catch (_) {}
      await _deleteParallelDownloadState(tmp);
      await _deleteAria2ControlFile(tmp);
    } catch (_) {}
  }

  void _emit({bool save = true}) {
    _controller.add(currentTasks);
    if (save) _saveTasks();
    _onDownloadEnded();
  }
}
