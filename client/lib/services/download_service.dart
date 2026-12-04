/// Download service — bundled aria2 download with Dart fallback + 7z extraction.
/// Windows: 7z.exe + 7z.dll (x64, full format support incl. RAR)
/// Linux:   7zz (standalone x64)
///
/// Flow: download(tmp) → validate(disk size) → extract

import "dart:async";
import "dart:convert";
import "dart:io";
import "dart:math";
import "dart:typed_data";
import 'package:crypto/crypto.dart';

import "package:flutter/services.dart" show MethodChannel, rootBundle;
import "package:flutter/widgets.dart"
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import "../models/log_models.dart";
import '../models/patch_progress.dart';
import "../services/logger_service.dart";
import "logged_http.dart" as http;
import "package:path_provider/path_provider.dart";
import "package:shared_preferences/shared_preferences.dart";

import "package:permission_handler/permission_handler.dart";
import "api_client.dart" show ApiClient, tokenForServer, userIdForServer;
import "server_origin.dart";
import "download_origin.dart";
import 'download_layout.dart';
import "tls_policy.dart";
import "archive_safety.dart";
import "download_tool_policy.dart";
import "notification_service.dart";

class _ToolRunResult {
  final int exitCode;
  final String output;
  const _ToolRunResult({required this.exitCode, required this.output});

  bool get warned => exitCode != 0;
}

class _ToolFailure implements Exception {
  final int exitCode;
  final String raw;
  final String message;
  const _ToolFailure(this.exitCode, this.raw, this.message);

  @override
  String toString() => message;
}

class DownloadHttpException implements Exception {
  final int statusCode;
  final String message;
  final int? retryAfterSeconds;

  DownloadHttpException(
    this.statusCode,
    this.message, {
    this.retryAfterSeconds,
  });

  @override
  String toString() => message;
}

// ────────────────────────────────────────────────────
// DownloadTask
// ────────────────────────────────────────────────────

class DownloadTask {
  final String taskId;
  String? entityFingerprint;
  String? _etag;
  bool streamPrefix = false;
  bool _resumeRequested = false;
  static String newTaskId() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  factory DownloadTask.fromSaved(Map<String, dynamic> data, Set<String> seen) {
    final id = data['taskId'];
    final ownsPartial = id is String &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(id) && seen.add(id);
    final task = DownloadTask(
      taskId: ownsPartial ? id : null,
      gameId: data['gameId'] ?? 0,
      versionId: data['versionId'] ?? 0,
      fileName: data['fileName'] ?? '',
      downloadUrl: '',
      serverBaseUrl: restoredDownloadOrigin(data),
      authUserId: restoredDownloadUserId(data),
      gameName: data['gameName'] ?? '',
      companyName: data['companyName'] ?? '',
      sourceType: data['sourceType'] ?? 'local',
      targetDir: data['targetDir'],
      patchLookupKey: data['patchLookupKey'],
      expectedBytes: data['expectedBytes'] ?? 0,
      status: data['status'] ?? 'failed',
      outputPath: data['outputPath'],
      installRelative: data['installRelative'] == null ? null : safeArchiveRelativePath(data['installRelative']),
    );
    if (ownsPartial) {
      task.receivedBytes = data['receivedBytes'] ?? 0;
      task.totalBytes = data['totalBytes'] ?? 0;
      task.progress = (data['progress'] ?? 0).toDouble();
      task.entityFingerprint = data['entityFingerprint'];
      task.streamPrefix = data['streamPrefix'] == true;
      task.needsPassword = data['needsPassword'] == true;
    }
    return task;
  }
  final int gameId;
  final int versionId;
  final String fileName;
  String downloadUrl;
  int expiresAt;
  String? serverBaseUrl;
  final String gameName;
  final String companyName;
  final String sourceType;
  /// Per-download output directory; falls back to the global download dir.
  final String? targetDir;
  final String? installRelative;
  /// Set for Steam patch injections so an expired signed link can be renewed.
  final String? patchLookupKey;
  /// Token of the server that created this task; never sent to another origin.
  String? authToken;
  final int? authUserId;
  /// Size declared by the server; 0 when unknown.
  int expectedBytes;

  String
  status; // pending, downloading, retrying, extracting, done, failed, paused, cancelled
  double progress;
  int receivedBytes;
  int totalBytes;
  int speedBytesPerSecond = 0;
  String? error;
  String? outputPath;
  final DateTime startedAt;
  http.Client? _client;
  Process? _downloadProcess;
  bool _cancelled = false;
  bool headersReceived = false;
  bool needsPassword = false;
  bool isApk = false;
  String? coverUrl;
  String? bgUrl;
  String? extractPassword;
  final List<http.Client> _clients = <http.Client>[];
  bool _triedPresetPassword = false;
  int _lastBytes = 0;
  DateTime _lastSpeedTime = DateTime.now();
  DateTime _lastNotifyTime = DateTime.now();

  DownloadTask({
    String? taskId,
    required this.gameId,
    required this.versionId,
    required this.fileName,
    required this.downloadUrl,
    this.expiresAt = 0,
    this.serverBaseUrl,
    required this.gameName,
    required this.companyName,
    this.sourceType = "local",
    this.targetDir,
    this.installRelative,
    this.patchLookupKey,
    this.authToken,
    this.authUserId,
    this.expectedBytes = 0,
    this.status = "pending",
    this.progress = 0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.error,
    this.outputPath,
  }) : taskId = taskId ?? newTaskId(), startedAt = DateTime.now();

  String get fileKey => sha256.convert(utf8.encode(jsonEncode([
    serverOrigin(serverBaseUrl), authUserId, gameId, versionId, patchLookupKey, taskId,
  ]))).toString();

  Map<String, String> headersForUrl(String url) {
    final origin = serverOrigin(serverBaseUrl);
    if (origin == null || origin != serverOrigin(url)) return {};
    final current = authUserId == null ? null : tokenForServer(origin, userId: authUserId);
    final token = current ?? authToken;
    return token == null || token.isEmpty ? {} : {"Authorization": "Bearer $token"};
  }

  Map<String, dynamic> toJson() => {
    "gameId": gameId,
    "versionId": versionId,
    "fileName": fileName,
    "taskId": taskId,
    "entityFingerprint": entityFingerprint,
    "streamPrefix": streamPrefix,
    "serverBaseUrl": serverBaseUrl,
    "authScopeVersion": 1,
    "authUserId": authUserId,
    "gameName": gameName,
    "companyName": companyName,
    "sourceType": sourceType,
    "targetDir": targetDir,
    'installRelative': installRelative,
    "patchLookupKey": patchLookupKey,
    "expectedBytes": expectedBytes,
    "status": status,
    "progress": progress,
    "receivedBytes": receivedBytes,
    "totalBytes": totalBytes,
    "needsPassword": needsPassword,
    "outputPath": outputPath,
    "startedAt": startedAt.toIso8601String(),
  };
}

// ────────────────────────────────────────────────────
// DownloadService
// ────────────────────────────────────────────────────

class DownloadService with WidgetsBindingObserver {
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

  bool _lifecycleInitialized = false;

  /// Call this once at app startup to enable auto-pause on lock screen (Android).
  void initLifecycle() {
    if (_lifecycleInitialized) return;
    _lifecycleInitialized = true;
    WidgetsBinding.instance.addObserver(this);
  }

  static const _foregroundChannel = MethodChannel(
    "com.github.senarepo/foreground",
  );
  static const _storageChannel = MethodChannel(
    "com.github.senarepo/storage",
  );

  Future<void> _startForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      await _foregroundChannel.invokeMethod("start");
    } catch (_) {}
  }

  Future<void> _stopForegroundService() async {
    if (!Platform.isAndroid) return;
    try {
      await _foregroundChannel.invokeMethod("stop");
    } catch (_) {}
  }

  bool _hasActiveDownloads() {
    return _tasks.any(
      (t) =>
          t.status == "downloading" ||
          t.status == "retrying" ||
          t.status == "extracting" ||
          t.status == "pending",
    );
  }

  void _onDownloadStarted() => _startForegroundService();

  void _onDownloadEnded() {
    if (!_hasActiveDownloads()) _stopForegroundService();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Background downloads continue via foreground service — no auto-pause
  }

  Future<void> _restoreTasks() async {
    try {
      await ApiClient.restoreToken();
      final prefs = await SharedPreferences.getInstance();
      final data = prefs.getStringList("saved_tasks") ?? [];
      final seen = <String>{};
      for (final json in data) {
        try {
          final task = DownloadTask.fromSaved(jsonDecode(json), seen);
          if (task.authUserId == null || tokenForServer(task.serverBaseUrl, userId: task.authUserId) == null) {
            task.status = 'paused';
            task.error = '请先登录原服务器和账号再继续下载';
          } else if (const {'downloading', 'pending', 'retrying', 'extracting'}.contains(task.status)) {
            task.status = 'pending';
          }
          _tasks.add(task);
        } catch (_) {
          LoggerService().warn('跳过无法解析的旧下载记录');
        }
      }
      if (data.isNotEmpty) await _writeTasks(prefs);
      for (final key in prefs.getKeys().where((k) => RegExp(r'^resume_(?:total_)?\d+_\d+$').hasMatch(k))) {
        await prefs.remove(key);
      }
      if (_tasks.isNotEmpty) _emit(save: false);
      _scheduleDownloads();
      unawaited(_cleanupStaleTempFiles());
    } catch (e, stackTrace) {
      LoggerService().record(
        LogLevel.warning,
        "download.tasks_restore_failed",
        "恢复下载任务失败",
        module: "download",
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _saveTasks() {
    _writes = _writes.catchError((_) {}).then((_) async {
      await _ready;
      await _writeTasks(await SharedPreferences.getInstance());
    });
    return _writes;
  }

  Future<void> _writeTasks(SharedPreferences prefs) async {
    try {
      final data = _tasks
          .where((t) => t.status != "done" && t.status != "cancelled")
          .map((t) => jsonEncode(t.toJson()))
          .toList();
      if (!await prefs.setStringList("saved_tasks", data)) throw StateError('下载队列写入失败');
    } catch (e, stackTrace) {
      LoggerService().record(
        LogLevel.warning,
        "download.tasks_save_failed",
        "保存下载任务失败",
        module: "download",
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  final List<DownloadTask> _tasks = [];
  final Set<DownloadTask> _runningTasks = <DownloadTask>{};
  final _controller = StreamController<List<DownloadTask>>.broadcast();
  int? _maxConcurrentDownloads;
  int? _downloadSpeedLimitKbps;
  bool _schedulingDownloads = false;
  DateTime _speedWindowStart = DateTime.now();
  int _speedWindowBytes = 0;

  // ── patch injection tracking (static so SteamService cross-instance access works) ──
  static final Map<String, _PatchInjection> _patchInjections = {};

  void cancelPatchInjection(String appId) {
    final inj = _patchInjections[appId];
    if (inj == null || inj.task.status == "done") return;
    inj.cancelled = true;
    inj.paused = false;
    _closeTaskClients(inj.task);
    inj.extractProcess?.kill();
    inj.extractProcess = null;
    // Also kill via instance-level _extractionProcess in case _runTool is mid-flight
    _killExtractor();
    inj.task._cancelled = true;
    inj.task.status = "cancelled";
    inj.task.error = "已取消";
    unawaited(_deleteFileQuietly(inj.tempPath));
    // The worker retains its slot until all writers have stopped.
    _emit();
  }

  void pausePatchInjection(String appId) {
    final inj = _patchInjections[appId];
    if (inj == null || inj.task.status == "done") return;
    inj.paused = true;
    if (inj.task.status == "downloading" ||
        inj.task.status == "retrying" ||
        inj.task.status == "pending") {
      _closeTaskClients(inj.task);
    } else if (inj.task.status == "extracting") {
      inj.extractProcess?.kill();
      inj.extractProcess = null;
      _killExtractor();
    }
    inj.task.status = "paused";
    _emit();
  }

  Stream<List<DownloadTask>> get tasks => _controller.stream;
  List<DownloadTask> get currentTasks => List.unmodifiable(_tasks);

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
      return await _storageChannel.invokeMethod<int>("freeBytes", {
        "path": path,
      });
    } catch (_) {
      return null;
    }
  }

  void _logTaskEvent(
    String event,
    String message,
    DownloadTask task, {
    Map<String, Object?> fields = const {},
  }) {
    unawaited(LoggerService().record(
      LogLevel.info,
      event,
      message,
      module: "下载",
      taskId: task.taskId,
      fields: {"game": task.gameName, ...fields},
    ));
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
    if (free == null || free >= needed) return true;
    t.status = "failed";
    t.error =
        "存储空间不足：需要约 ${_formatSize(needed)}，剩余 ${_formatSize(free)}。"
        "请清理空间或更换下载目录。";
    LoggerService().warn(
      "insufficient space: path=$path needed=$needed free=$free",
    );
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
    _maxConcurrentDownloads = (prefs.getInt("max_concurrent_downloads") ?? 3)
        .clamp(1, 10)
        .toInt();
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
    _speedWindowStart = DateTime.now();
    _speedWindowBytes = 0;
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
          if (task.status == "pending" && !_runningTasks.contains(task)) {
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

  static final _preparedPatches = <String, String>{};

  /// Download a patch file to temp, extract to installDir, return (error, outputDir) tuple.
  /// Patch injection can be cancelled/paused via [cancelPatchInjection]/[pausePatchInjection].
  Future<(String?, String?)> downloadPatch({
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
  }) async {
    final taskToken = tokenForServer(serverBaseUrl);
    final taskUserId = userIdForServer(serverBaseUrl);
    final dir = await downloadDir;
    if (_patchInjections.containsKey(appId)) return ('此游戏已有补丁任务', null);
    final cacheKey = sha256.convert(utf8.encode(jsonEncode([serverBaseUrl, taskUserId, appId, patchLookupKey, patchFilename]))).toString();
    final ext = patchFilename.contains(".")
        ? patchFilename.substring(patchFilename.lastIndexOf("."))
        : "";
    if (!RegExp(r'^\.[A-Za-z0-9]{1,8}$').hasMatch(ext)) return ('补丁扩展名无效', null);
    final preparedFile = File("${dir}${Platform.pathSeparator}.patch_$cacheKey$ext");
    // Track injection state for cross-instance cancellation
    final task = DownloadTask(
      gameId: appId.hashCode,
      versionId: appId.hashCode,
      fileName: patchFilename,
      downloadUrl: downloadUrl,
      gameName: "Steam Patch",
      companyName: "Steam",
      sourceType: sourceType,
      patchLookupKey: patchLookupKey,
      expiresAt: expiresAt,
      serverBaseUrl: serverBaseUrl,
      authToken: taskToken,
      authUserId: taskUserId,
    );
    final tmpPath = "${dir}${Platform.pathSeparator}.patch_${task.fileKey}$ext";
    final tmp = File(tmpPath);
    final inj = _PatchInjection(task: task, tempPath: tmpPath);
    _patchInjections[appId] = inj;
    String? patchExtractDir;
    String? patchBackupDir;
    Future<void> cleanupPatchTempDirs() async {
      if (patchExtractDir != null) {
        try {
          await Directory(patchExtractDir!).delete(recursive: true);
        } catch (_) {}
      }
      if (patchBackupDir != null) {
        try {
          await Directory(patchBackupDir!).delete(recursive: true);
        } catch (_) {}
      }
    }

    try {
      String? verifiedDigest;
      final known = _preparedPatches[cacheKey];
      final wanted = expectedSha256.isEmpty ? known : expectedSha256;
      if (wanted != null && await preparedFile.exists()) {
        await preparedFile.rename(tmpPath);
        final hash = await _patchDigest(tmp, task, PatchStage.checkingCache, onProgress);
        if (hash == wanted) verifiedDigest = hash;
      }
      if (verifiedDigest == null) {
        if (known != null && await tmp.exists()) {
          await tmp.delete();
          task.receivedBytes = 0;
        }
        _preparedPatches.remove(cacheKey);
        task.status = "downloading";
        onProgress?.call(const PatchProgress(PatchStage.downloading));
        final updates = onProgress == null ? null : _controller.stream.listen((_) {
          if (task.status == 'downloading' || task.status == 'retrying') {
            onProgress(PatchProgress(task.status == 'retrying' ? PatchStage.retrying : PatchStage.downloading,
                received: task.receivedBytes, total: task.totalBytes, speed: task.speedBytesPerSecond));
          }
        });
        try {
          await _download(task, tmp);
        } finally {
          await updates?.cancel();
        }
      }
      if (_stopped(task)) {
        if (task.status != "paused") {
          try {
            await tmp.delete();
          } catch (_) {}
        }
        await cleanupPatchTempDirs();
        return (task.status == "paused" ? "已暂停" : "已取消", null);
      }
      if (task.status == "failed") return (task.error ?? "下载失败", null);

      final archiveStage = verifiedDigest == null ? PatchStage.readingArchive : PatchStage.readingCachedArchive;
      onProgress?.call(PatchProgress(archiveStage));
      final exe = await _getSevenZipPath();
      if (_stopped(task)) throw StateError('补丁任务已停止');
      final files = <String>[];
      await _inspectArchive(exe, tmp.path, injectionAppId: appId, onEntry: inspectOnly == null ? null : (path, directory) {
        if (!directory) files.add(path);
        if (files.length > 30000) throw const ArchiveSafetyException('补丁清单过大，请手动配置');
      });
      if (inspectOnly != null || expectedSha256.isNotEmpty) {
        final digest = verifiedDigest ?? await _patchDigest(tmp, task, PatchStage.hashing, onProgress);
        if (_stopped(task)) throw StateError('补丁任务已停止');
        if (expectedSha256.isNotEmpty && digest != expectedSha256) {
          throw const ArchiveSafetyException('补丁文件与配置时不同，请管理员重新核对规则');
        }
        if (inspectOnly != null) {
          await tmp.rename(preparedFile.path);
          _preparedPatches[cacheKey] = digest;
          await inspectOnly(digest, files);
          return (null, null);
        }
      }
      final installTree = await SafeFileTree.open(installDir);
      String destDir = installTree.root;
      if (targetDir != null && targetDir.isNotEmpty) {
        await installTree.ensureDirectory(targetDir);
        destDir = await installTree.checkedPath(targetDir);
      }

      task.status = "extracting";
      onProgress?.call(const PatchProgress(PatchStage.extracting));

      final tmpExtract = (await Directory(dir).createTemp(".patch_ext_")).path;
      patchExtractDir = tmpExtract;
      LoggerService().info(
        "patch extract: $exe x -y -p- -o$tmpExtract ${tmp.path}",
      );
      await Directory(tmpExtract).create(recursive: true);
      await _runTool(
        exe,
        ["x", "-y", "-p-", "-bsp1", "-o$tmpExtract", "--", tmp.path],
        timeout: 1800,
        injectionAppId: appId,
        onProgress: (p) {
          onProgress?.call(PatchProgress(PatchStage.extracting, extractedFraction: p));
        },
      );
      if (_stopped(task)) {
        try {
          await Directory(tmpExtract).delete(recursive: true);
        } catch (_) {}
        if (task.status != "paused") {
          try {
            await tmp.delete();
          } catch (_) {}
        }
        await cleanupPatchTempDirs();
        return (task.status == "paused" ? "已暂停" : "已取消", null);
      }
      LoggerService().info(
        "patch extract done: tmp=$tmpExtract patchDir=$patchDir targetDir=$targetDir destDir=$destDir",
      );
      final extractedTree = await SafeFileTree.open(tmpExtract);
      await extractedTree.entries();
      String sourceDir = extractedTree.root;
      if (patchDir != null && patchDir.isNotEmpty) {
        String pd;
        try {
          pd = await extractedTree.checkedPath(patchDir);
        } catch (e) {
          await Directory(tmpExtract).delete(recursive: true);
          return ("补丁源目录非法: $patchDir", null);
        }
        LoggerService().info("patch resolve: looking for $pd");
        if (await Directory(pd).exists()) {
          sourceDir = pd;
        } else {
          await Directory(tmpExtract).delete(recursive: true);
          return ("补丁源目录不存在: $patchDir（请检查压缩包内容）", null);
        }
      }
      final backupDir = (await Directory(dir).createTemp(".patch_backup_")).path;
      patchBackupDir = backupDir;
      await Directory(backupDir).create(recursive: true);
      await installTree.checkRoot();
      if (targetDir != null && targetDir.isNotEmpty) {
        await installTree.checkedPath(targetDir);
      }
      LoggerService().info("patch merge with rollback: $sourceDir -> $destDir");
      onProgress?.call(const PatchProgress(PatchStage.installing));
      await _copyMergeWithRollback(
        task,
        sourceDir,
        destDir,
        backupDir,
      );
      task.status = "done";
      try {
        await Directory(tmpExtract).delete(recursive: true);
      } catch (_) {}
      try {
        await Directory(backupDir).delete(recursive: true);
      } catch (_) {}
      patchBackupDir = null;
      LoggerService().info("patch merge done");
      try {
        await tmp.delete();
        _preparedPatches.remove(cacheKey);
      } catch (_) {}
      return (null, destDir);
    } catch (e) {
      if (e is ArchiveRollbackException) {
        patchBackupDir = null;
        await cleanupPatchTempDirs();
        return (e.toString(), null);
      }
      if (_stopped(task)) {
        if (task.status != "paused") {
          try {
            await tmp.delete();
          } catch (_) {}
        }
        await cleanupPatchTempDirs();
        return (task.status == "paused" ? "已暂停" : "已取消", null);
      }
      if (inspectOnly == null || !_preparedPatches.containsKey(cacheKey)) {
        try { await tmp.delete(); } catch (_) {}
      }
      await cleanupPatchTempDirs();
      return ("$e", null);
    } finally {
      await _deleteFileQuietly(tmp.path);
      await _deleteParallelDownloadState(tmp);
      await _deleteAria2ControlFile(tmp);
      _patchInjections.remove(appId);
    }
  }

  Future<String> _patchDigest(File file, DownloadTask task, PatchStage stage,
      void Function(PatchProgress)? onProgress) async {
    final total = await file.length();
    var received = 0;
    final interval = Stopwatch()..start();
    onProgress?.call(PatchProgress(stage, total: total));
    final chunks = file.openRead().map((chunk) {
      if (_stopped(task)) throw StateError('补丁任务已停止');
      received += chunk.length;
      if (received == total || interval.elapsedMilliseconds >= 200) {
        onProgress?.call(PatchProgress(stage, received: received, total: total));
        interval.reset();
      }
      return chunk;
    });
    return (await sha256.bind(chunks).first).toString();
  }

  // ── public API ──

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
  }) {
    final task =
        DownloadTask(
            gameId: gameId,
            versionId: versionId,
            fileName: fileName,
            downloadUrl: downloadUrl,
            expiresAt: expiresAt,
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
    _emit();
    _scheduleDownloads();
    return task;
  }

  void pauseTask(DownloadTask task) async {
    if (task.status == "downloading" || task.status == "retrying") {
      _closeTaskClients(task);
      task.status = "paused";
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.paused", "已暂停下载", task);
    } else if (task.status == "extracting") {
      _killExtractor();
      task.status = "paused";
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.paused", "已暂停解压", task);
    }
  }

  void resumeTask(DownloadTask task) async {
    if (task.status == "paused") {
      if (_runningTasks.contains(task)) {
        task._resumeRequested = true;
        return;
      }
      task.status = "pending";
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.resumed", "已继续下载", task);
    }
  }

  Future<void> retryTask(DownloadTask task) async {
    if (task.status == "failed") {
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
      task.status = "pending";
      task.error = null;
      task.needsPassword = false;
      task.headersReceived = false;
      task._triedPresetPassword = false;
      task.progress = task.totalBytes > 0
          ? task.receivedBytes / task.totalBytes
          : 0;
      _emit();
      _scheduleDownloads();
      _logTaskEvent("download.retried", "已重试下载", task);
    }
  }

  Future<void> refreshPasswordFromServer(DownloadTask task) async {
    final base = task.serverBaseUrl;
    if (base == null || base.isEmpty) return;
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
          final password =
              (version["extract_password"] ?? "").toString().trim();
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
    if (task.status == "failed" && task.needsPassword) {
      task.extractPassword = password.trim();
      task.status = "extracting";
      task.error = null;
      task.needsPassword = false;
      _emit();
      _saveTasks();
      _runWithPassword(task, password);
    }
  }

  Future<void> _runWithPassword(DownloadTask t, String password) async {
    final dir = await _taskDir(t);
    final supportDir = (await getApplicationSupportDirectory()).path;
    final tmp = File(_tempArchivePath(supportDir, t));
    try {
      t._cancelled = false;
      final (outDir, gameDir) = await _installLocation(t, dir);

      if (await tmp.exists()) {
        final archiveBytes = await tmp.length();
        if (!await _ensureFreeSpace(
          t,
          outDir,
          archiveBytes + 256 * 1024 * 1024,
        )) {
          return;
        }
      }
      t.status = "extracting";
      t.progress = 0.0;
      _emit();
      await Future.delayed(const Duration(milliseconds: 100));
      if (t._cancelled || t.status == "cancelled") return;
      await _extract(tmp.path, outDir, gameDir, null, password, t);
      try {
        await tmp.delete();
      } catch (_) {}
      t.status = "done";
      t.outputPath = "${outDir}${Platform.pathSeparator}$gameDir";
      _emit();
      NotificationService().showCompleted(id: t.gameId, gameName: t.gameName);
    } catch (e) {
      NotificationService().cancel(t.gameId);
      if (e is! ArchiveRollbackException && _stopped(t)) return;
      final errStr = "$e";
      if (_isEncryptedError(errStr)) {
        t.needsPassword = true;
        t.status = "failed";
        t.error = "需要密码";
      } else {
        t.status = "failed";
        t.error = errStr;
      }
      _emit();
    }
  }

  void cancelTask(DownloadTask task) {
    if (task.status == "downloading" ||
        task.status == "pending" ||
        task.status == "retrying" ||
        task.status == "extracting" ||
        task.status == "paused") {
      _closeTaskClients(task);
      _killExtractor();
      task._cancelled = true;
      task.status = "cancelled";
      task.error = "已取消";
      NotificationService().cancel(task.gameId);
      _runningTasks.remove(task);
      _emit();
      _cleanupTemp(task);
      _scheduleDownloads();
      _logTaskEvent("download.cancelled", "已取消下载", task);
    } else if (task.status == "failed") {
      task.status = "cancelled";
      NotificationService().cancel(task.gameId);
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

  // ── binary management ──

  String? _sevenZipPath;
  String? _extractorFailure;
  String? _aria2Path;
  Process? _extractionProcess;
  bool _userSkippedSetup = false;
  Future<bool> Function()? onSetupNeeded;

  Future<int?> _get7zaVersion(String path) async {
    try {
      final r = await Process.run(
        Platform.isAndroid ? "/system/bin/linker64" : path,
        Platform.isAndroid ? [path] : [],
      ).timeout(const Duration(seconds: 3));
      return sevenZipVersion("${r.stdout}${r.stderr}");
    } catch (_) {
      return null;
    }
  }

  Future<String> _getSevenZipPath() async {
    if (_extractorFailure != null) {
      throw Exception("解压组件与设备不兼容：$_extractorFailure");
    }
    if (_sevenZipPath != null) return _sevenZipPath!;

    final dir = await getApplicationSupportDirectory();
    final exeName = Platform.isWindows ? "7z.exe" : "7zz";
    final dest = File("${dir.path}/$exeName");

    if (await dest.exists()) {
      final v = await _get7zaVersion(dest.path);
      if (v == null || v < minimumSevenZipVersion) {
        LoggerService().warn(
          "Bundled 7zz cache invalid; replacing from assets: version=${v ?? "unknown"}",
        );
        try {
          await dest.delete();
        } catch (_) {}
        try {
          await File("${dir.path}/7z.dll").delete();
        } catch (_) {}
      }
      // Also clean up old 7za from previous versions
      try {
        await File("${dir.path}/7za.exe").delete();
      } catch (_) {}
      try {
        await File("${dir.path}/7za.dll").delete();
      } catch (_) {}
    }

    if (!await dest.exists()) {
      // Extract from bundled assets
      bool ok = false;
      try {
        LoggerService().info(
          "Loading 7zz from assets: assets/binaries/$exeName",
        );
        final data = await rootBundle.load("assets/binaries/$exeName");
        LoggerService().info(
          "7zz size from assets: ${data.buffer.lengthInBytes} bytes",
        );
        await dest.writeAsBytes(data.buffer.asUint8List());
        // 7z.dll (Windows only — full format support incl. RAR)
        if (Platform.isWindows) {
          try {
            final dll = await rootBundle.load("assets/binaries/7z.dll");
            await File(
              "${dir.path}/7z.dll",
            ).writeAsBytes(dll.buffer.asUint8List());
          } catch (_) {}
        }
        if (Platform.isLinux || Platform.isAndroid) {
          try {
            await Process.run(
              Platform.isAndroid ? "/system/bin/chmod" : "chmod",
              ["+x", dest.path],
            );
          } catch (_) {}
        }
        final version = await _get7zaVersion(dest.path);
        if (version == null || version < minimumSevenZipVersion) {
          throw Exception("解压组件校验失败");
        }
        if (await dest.exists()) ok = true;
      } catch (e, stackTrace) {
        LoggerService().warn("Bundled 7zz setup failed", e, stackTrace);
        try {
          await dest.delete();
        } catch (_) {}
      }

      if (!ok && Platform.isAndroid) {
        throw Exception("解压组件校验失败，请重新安装应用");
      }

      if (!ok && Platform.isLinux) {
        final systemExe = await _findSystemSevenZip();
        if (systemExe != null) {
          LoggerService().info("Using system 7-Zip: $systemExe");
          _sevenZipPath = systemExe;
          return _sevenZipPath!;
        }
      }

      // Download fallback
      if (!ok &&
          !Platform.isAndroid &&
          onSetupNeeded != null &&
          !_userSkippedSetup) {
        if (!await onSetupNeeded!()) {
          _userSkippedSetup = true;
          throw Exception("需要 7-Zip 才能解压。请安装后再试。");
        }
        await _downloadBinary(dest, dir.path);
      }

      if (!await dest.exists()) {
        throw Exception("解压组件未就绪。请将 $exeName 放到 ${dir.path}");
      }
    }

    _sevenZipPath = dest.path;
    try {
      await _verifyExtractorRuns(_sevenZipPath!);
    } catch (e) {
      if (Platform.isLinux) {
        final systemExe = await _findSystemSevenZip();
        if (systemExe != null) {
          LoggerService().warn(
            "bundled 7zz failed self-check; using system 7z: $systemExe",
          );
          _sevenZipPath = systemExe;
          _extractorFailure = null;
          return systemExe;
        }
      }
      rethrow;
    }
    return _sevenZipPath!;
  }

  /// Verify the bundled 7zz can actually run on this device (wrong page size,
  /// missing libc++, corrupted asset). Cached after the first success.
  Future<void> _verifyExtractorRuns(String path) async {
    if (_extractorProbeOk == path) return;
    try {
      final result = await Process.run(
        Platform.isAndroid ? "/system/bin/linker64" : path,
        Platform.isAndroid ? [path, "i"] : ["i"],
      ).timeout(const Duration(seconds: 8));
      final output = "${result.stdout}${result.stderr}";
      if (result.exitCode != 0 || !isSupportedSevenZip(output)) {
        throw Exception(
          "解压组件与设备不兼容：exit=${result.exitCode} "
          "${_firstLine(output)}",
        );
      }
      _extractorProbeOk = path;
      _extractorFailure = null;
    } catch (e) {
      LoggerService().warn("extractor self-check failed: $path ($e)");
      _extractorFailure = _firstLine("$e");
      _sevenZipPath = null;
      _extractorProbeOk = null;
      throw Exception("解压组件与设备不兼容，请更新应用后重试");
    }
  }

  String? _extractorProbeOk;

  Future<String?> _findSystemSevenZip() async {
    for (final name in ["7zz", "7z"]) {
      final version = await _get7zaVersion(name);
      if (version != null && version >= minimumSevenZipVersion) return name;
    }
    return null;
  }

  Future<void> _downloadBinary(File dest, String dir) async {
    if (Platform.isWindows) {
      // Download installer, run silently, copy 7z.exe + 7z.dll
      final tmp = File("$dir/_7z_installer.exe");
      final client = http.Client();
      try {
        final resp = await client.send(
          http.Request(
            "GET",
            Uri.parse(sevenZipDownloadUrl(windows: true)),
          ),
        );
        if (resp.statusCode != 200) throw Exception("HTTP ${resp.statusCode}");
        final sink = tmp.openWrite();
        await for (final c in resp.stream) sink.add(c);
        await sink.flush();
        await sink.close();
        await Process.run(tmp.path, ["/S"]);
        for (final d in [
          "C:/Program Files/7-Zip",
          r"C:\Program Files (x86)\7-Zip",
        ]) {
          final src = File("$d/7z.exe");
          if (await src.exists()) {
            await src.copy(dest.path);
            try {
              await File("$d/7z.dll").copy("${dir}/7z.dll");
            } catch (_) {}
            break;
          }
        }
        await tmp.delete();
      } finally {
        client.close();
      }
    } else {
      final architecture = await Process.run("uname", ["-m"]);
      final machine = "${architecture.stdout}".trim();
      if (architecture.exitCode != 0 || !["x86_64", "aarch64", "arm64"].contains(machine)) {
        throw Exception("不支持此设备的解压组件下载");
      }
      final tmp = File("$dir/_7z_dl");
      final client = http.Client();
      try {
        final resp = await client.send(
          http.Request(
            "GET",
            Uri.parse(sevenZipDownloadUrl(windows: false, arm64: machine != "x86_64")),
          ),
        );
        if (resp.statusCode != 200) throw Exception("HTTP ${resp.statusCode}");
        final sink = tmp.openWrite();
        await for (final c in resp.stream) sink.add(c);
        await sink.close();
        await Process.run("tar", ["-xf", tmp.path, "-C", dir]);
        await tmp.delete();
      } finally {
        client.close();
      }
    }
  }

  // ── core run loop ──

  Future<void> _run(DownloadTask t) async {
    final dir = await _taskDir(t);
    // Temp file in app internal storage — external storage may delete it
    final supportDir = (await getApplicationSupportDirectory()).path;
    final tmp = File(_tempArchivePath(supportDir, t));
    try {
      t._cancelled = false;
      final (outDir, gameDir) = await _installLocation(t, dir);

      if (t.downloadUrl.isEmpty) {
        if (t.authUserId == null || tokenForServer(t.serverBaseUrl, userId: t.authUserId) == null) {
          t.status = 'paused';
          t.error = '请先登录原服务器和账号再继续下载';
          _emit();
          return;
        }
        await _refreshSignedDownloadLink(t);
        await refreshPasswordFromServer(t);
      }
      if (t.expectedBytes > 0 &&
          !await _ensureFreeSpace(
            t,
            dir,
            t.expectedBytes * 2 + 512 * 1024 * 1024,
          )) {
        return;
      }

      // Download + extract with extract-level retry
      const maxExtractRetries = 2;
      for (int retry = 0; retry <= maxExtractRetries; retry++) {
        if (t._cancelled) {
          try {
            LoggerService().warn("DELETING temp file: $tmp");
            await tmp.delete();
          } catch (_) {}
          return;
        }
        if (t.status == "paused") return;

        // Phase 1: download
        t.status = "downloading";
        _onDownloadStarted();
        _emit();
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: 0,
          receivedBytes: 0,
          totalBytes: t.totalBytes,
        );
        await _download(t, tmp);
        if (_stopped(t)) return;
        if (t.expectedBytes > 0 && await tmp.exists()) {
          final actual = await tmp.length();
          if (actual != t.expectedBytes) {
            final contentLength = t.totalBytes;
            if (contentLength > 0 && actual == contentLength) {
              // The library record is stale; trust the transfer length.
              LoggerService().warn(
                "server size metadata stale: expected=${t.expectedBytes} "
                "contentLength=$contentLength actual=$actual",
              );
            } else {
              LoggerService().warn(
                "download size mismatch: expected=${t.expectedBytes} "
                "contentLength=$contentLength actual=$actual",
              );
              try {
                await tmp.delete();
              } catch (_) {}
              t.receivedBytes = 0;
              t.totalBytes = 0;
              throw Exception(
                "下载文件大小不符：服务端声明 ${t.expectedBytes} 字节，实际 $actual 字节",
              );
            }
          }
        }
        // The archive already occupies disk; extraction needs roughly its
        // size again. Check before handing the file to 7-Zip.
        if (await tmp.exists()) {
          final archiveBytes = await tmp.length();
          if (!await _ensureFreeSpace(
            t,
            outDir,
            archiveBytes + 256 * 1024 * 1024,
          )) {
            return;
          }
        }
        if (t._cancelled) {
          try {
            LoggerService().warn("DELETING temp file: $tmp");
            await tmp.delete();
          } catch (_) {}
          return;
        }
        if (t.status == "paused") return;

        // Check if APK — move to output dir, skip extraction
        if (t.fileName.toLowerCase().endsWith(".apk")) {
          t.isApk = true;
          final tree = await SafeFileTree.open(outDir);
          final apkFile = File(await tree.checkedPath(gameDir));
          await _publishInstall(() async {
            if (_stopped(t)) return;
            await tree.checkedPath(gameDir);
            try {
              await tmp.rename(apkFile.path);
            } on FileSystemException {
              final staging = await Directory(outDir).createTemp('.sena_apk_');
              try {
                final copy = await tmp.copy('${staging.path}${Platform.pathSeparator}package.apk');
                if (_stopped(t)) return;
                await tree.checkedPath(gameDir);
                await copy.rename(apkFile.path);
                await _deleteFileQuietly(tmp.path);
              } finally {
                await staging.delete(recursive: true);
              }
            }
          });
          if (_stopped(t)) return;
          t.status = "done";
          t.outputPath = apkFile.path;
          t.progress = 1.0;
          _emit();
          NotificationService().showCompleted(
            id: t.gameId,
            gameName: t.gameName,
          );
          return;
        }

        // Phase 2: extract
        t.status = "extracting";
        t.progress = 0.0;
        _emit();
        await Future.delayed(const Duration(milliseconds: 100));
        try {
          final presetPassword = t.extractPassword?.trim() ?? "";
          if (presetPassword.isNotEmpty) t._triedPresetPassword = true;
          await _extract(tmp.path, outDir, gameDir, (p) {
            if (p > t.progress) {
              t.progress = p;
              _emit();
            }
          }, presetPassword.isEmpty ? null : presetPassword, t);
          t.progress = 1.0;
          _emit();

          try {
            await tmp.delete();
          } catch (_) {}
          break; // success
        } catch (e) {
          if (e is ArchiveRollbackException) rethrow;
          if (t._cancelled) {
            try {
              LoggerService().warn("DELETING temp file: $tmp");
              await tmp.delete();
            } catch (_) {}
            return;
          }
          if (t.status == "paused") return;
          final errStr = "$e";
          if (_isEncryptedError(errStr)) rethrow;
          if (_isExtractorMissingError(errStr)) rethrow;
          // Re-download only for likely-truncated downloads; a bad source or an
          // incompatible extractor would fail the same way three times.
          final retryable =
              _isArchiveIntegrityError(errStr) && _looksTruncatedDownload(errStr);
          if (retryable && retry < maxExtractRetries) {
            try {
              LoggerService().warn("DELETING temp file: $tmp");
              await tmp.delete();
            } catch (_) {}
            t.receivedBytes = 0;
            t.totalBytes = 0;
            t.status = "retrying";
            _emit();
            await Future.delayed(const Duration(seconds: 2));
            if (_stopped(t)) return;
            continue;
          }
          rethrow;
        }
      }

      // Phase 3: done
      t.status = "done";
      t.outputPath = "${outDir}${Platform.pathSeparator}$gameDir";
      _emit();
      LoggerService().record(
        LogLevel.info,
        "download.completed",
        "下载与解压完成",
        module: "download",
        taskId: t.taskId,
        fields: {"game": t.gameName, "bytes": t.receivedBytes},
      );
      NotificationService().showCompleted(id: t.gameId, gameName: t.gameName);
    } catch (e) {
      if (e is ArchiveRollbackException) {
        NotificationService().cancel(t.gameId);
        t.status = "failed";
        t.needsPassword = false;
        t.error = "$e";
        _emit();
        return;
      }
      if (t._cancelled) {
        NotificationService().cancel(t.gameId);
        try {
          LoggerService().warn("DELETING temp file: $tmp");
          await tmp.delete();
        } catch (_) {}
        return;
      }
      if (t.status == "paused") return;
      NotificationService().cancel(t.gameId);
      final errStr = "$e";
      LoggerService().record(
        LogLevel.error,
        "download.failed",
        "下载或解压失败",
        module: "download",
        taskId: t.taskId,
        fields: {"game": t.gameName, "status": t.status},
        error: e,
        stackTrace: StackTrace.current,
      );
      // Check if archive is password-protected
      if (_isEncryptedError(errStr)) {
        final presetPassword = t.extractPassword?.trim() ?? "";
        if (presetPassword.isNotEmpty && !t._triedPresetPassword) {
          t._triedPresetPassword = true;
          t.status = "extracting";
          t.error = null;
          t.needsPassword = false;
          _emit();
          await _runWithPassword(t, presetPassword);
          return;
        }
        t.needsPassword = true;
        t.status = "failed";
        t.error = "需要密码";
      } else {
        t.status = "failed";
        t.error = errStr;
      }
      _emit();
    } finally {
      _runningTasks.remove(t);
      if (t.status == 'paused' && t._resumeRequested) {
        t._resumeRequested = false;
        t.status = 'pending';
        _emit();
      }
      _onDownloadEnded();
      _scheduleDownloads();
    }
  }

  bool _isEncryptedError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("password") ||
        lower.contains("encrypted") ||
        lower.contains("wrong password") ||
        lower.contains("can't open encrypted") ||
        err.contains("压缩包需要密码") ||
        err.contains("密码不正确") ||
        err.contains("需要密码");
  }

  bool _isExtractorMissingError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("permission denied") ||
        lower.contains("cannot run") ||
        lower.contains("no such file") ||
        lower.contains("process exception") ||
        lower.contains("not executable") ||
        lower.contains("bad elf") ||
        lower.contains("解压组件未就绪") ||
        lower.contains("解压组件校验失败") ||
        lower.contains("解压组件与设备不兼容") ||
        lower.contains("exec format error") ||
        lower.contains("cannot execute");
  }

  /// True when the error points at a truncated transfer rather than a bad
  /// source file or an extractor problem.
  bool _looksTruncatedDownload(String err) {
    final lower = err.toLowerCase();
    return lower.contains("unexpected end") ||
        lower.contains("headers error") ||
        lower.contains("文件不完整") ||
        lower.contains("下载不完整");
  }

  bool _isArchiveIntegrityError(String err) {
    final lower = err.toLowerCase();
    return lower.contains("crc failed") ||
        lower.contains("crc error") ||
        lower.contains("crc_error") ||
        lower.contains("data error") ||
        lower.contains("checksum") ||
        lower.contains("压缩包校验失败") ||
        lower.contains("文件可能已损坏") ||
        lower.contains("下载不完整") ||
        lower.contains("archive is corrupted") ||
        lower.contains("unexpected end") ||
        lower.contains("headers error");
  }

  String _extractFailedArchivePath(String err) {
    // Only real per-file failures name the entry; a generic ERROR/exit line
    // used to be shown as if it were the failing file.
    final patterns = [
      RegExp(r'CRC Failed\s*:\s*([^\r\n]+)', caseSensitive: false),
      RegExp(r'Data Error\s*:\s*([^\r\n]+)', caseSensitive: false),
      RegExp(r'Can ?not open file\s*:\s*([^\r\n]+)', caseSensitive: false),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(err);
      final value = match?.group(1)?.trim();
      if (value != null && value.isNotEmpty) return value;
    }
    return "";
  }

  String _firstLine(String value) {
    final line = value.split(RegExp(r"\r?\n")).first.trim();
    if (line.isEmpty) return "无输出";
    return line.length > 200 ? line.substring(0, 200) : line;
  }

  bool _isContentCorruptError(String error) {
    return error.contains("内容校验失败") ||
        error.contains("压缩包格式无效") ||
        error.contains("压缩包无法读取") ||
        error.contains("文件不完整") ||
        error.contains("下载不完整") ||
        error.contains("下载文件大小不符");
  }

  String _formatToolError(String err) {
    final raw = err.trim();
    if (raw.isEmpty) return "解压工具执行失败";
    if (_isEncryptedError(raw)) return "压缩包需要密码或密码不正确";
    final lower = raw.toLowerCase();
    if (lower.contains("headers error") ||
        lower.contains("unexpected end") ||
        lower.contains("is not archive") ||
        lower.contains("cannot open as archive") ||
        lower.contains("can not open as archive")) {
      return "压缩包格式无效或文件不完整（7-Zip: ${_firstLine(raw)}）。点击重试将重新下载。";
    }
    if (lower.contains("no space left") || lower.contains("not enough space")) {
      return "存储空间不足，无法解压";
    }
    if (lower.contains("permission denied") ||
        lower.contains("access is denied") ||
        lower.contains("cannot create")) {
      return "没有写入权限，无法解压到目标目录";
    }
    if (_isArchiveIntegrityError(raw)) {
      final failedPath = _extractFailedArchivePath(raw);
      final suffix = failedPath.isEmpty ? "" : "\n失败文件: $failedPath";
      return "压缩包内容校验失败（7-Zip: ${_firstLine(raw)}）$suffix。点击重试将重新下载。";
    }
    return raw;
  }

  // ── download ──

  static const _maxRetries = 3;
  static const _retryDelays = [1, 3, 7]; // seconds
  static const _downloadConnectTimeout = Duration(seconds: 20);
  static const _downloadIdleTimeout = Duration(seconds: 45);
  static const _downloadUserAgent = "Sena-Repo Downloader";
  static const _browserDownloadUserAgent =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36";
  static const List<int> _openListAria2SplitCandidates = [4, 2, 1];
  static const _parallelDownloadMinSize = 32 * 1024 * 1024;
  static const _parallelDownloadMinPartSize = 8 * 1024 * 1024;
  static const _parallelDownloadMaxParts = 8;
  static const _parallelDownloadMax429RetriesAtOne = 5;
  static const _parallelDownloadMaxTransientRetriesAtOne = 3;

  Future<void> _refreshSignedDownloadLink(DownloadTask task) async {
    final origin = serverOrigin(task.serverBaseUrl);
    final patchKey = task.patchLookupKey;
    if (origin == null || (patchKey == null && (task.gameId <= 0 || task.versionId <= 0))) {
      throw DownloadHttpException(401, "下载链接已过期，无法刷新");
    }
    final client = http.Client();
    try {
      final uri = Uri.parse(patchKey == null
          ? "$origin/api/download/${task.gameId}/${task.versionId}/link"
          : "$origin/api/steam/patches/${Uri.encodeComponent(patchKey)}/link");
      final response = await client
          .post(uri, headers: _downloadAuthHeaders(task))
          .timeout(_downloadConnectTimeout);
      if (response.statusCode != 200) {
        throw DownloadHttpException(
          response.statusCode,
          "刷新下载链接失败: HTTP ${response.statusCode}",
          retryAfterSeconds: _retryAfterSeconds(response.headers["retry-after"]),
        );
      }
      final payload = jsonDecode(response.body) as Map<String, dynamic>;
      final url = payload["url"]?.toString() ?? "";
      if (url.isEmpty) throw DownloadHttpException(502, "服务器返回空下载链接");
      task.downloadUrl = url;
      task.expiresAt = int.tryParse("${payload["expires_at"] ?? 0}") ?? 0;
      task.serverBaseUrl = origin;
      LoggerService().info(
        patchKey == null
            ? "download link refreshed gameId=${task.gameId} versionId=${task.versionId}"
            : "patch download link refreshed lookupKey=$patchKey",
      );
    } finally {
      client.close();
    }
  }

  Map<String, String> _downloadAuthHeaders(DownloadTask task) =>
      task.headersForUrl(task.serverBaseUrl ?? "");

  static int? _retryAfterSeconds(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    return seconds != null && seconds >= 0 ? seconds : null;
  }

  Future<void> _download(DownloadTask t, File dest) async {
    var refreshedLink = false;
    for (int attempt = 0; attempt <= _maxRetries; attempt++) {
      if (_stopped(t)) return;

      try {
        t.headersReceived = false;
        await _prepareTransfer(t, dest);
        if (_stopped(t)) return;
        if (t.streamPrefix && t.totalBytes > 0 && t.receivedBytes == t.totalBytes) return;
        final usedAria2 = t.receivedBytes == 0 && await _attemptAria2(t, dest);
        if (!usedAria2) {
          if (await File('${dest.path}.aria2').exists()) await _discardAria2Partial(t, dest);
          final usedParallel = t._etag != null && await _attemptParallel(t, dest);
          if (!usedParallel) {
            await _attempt(t, dest);
          }
        }
        if (!_stopped(t)) t.streamPrefix = true;
        return; // success
      } on DownloadHttpException catch (e) {
        if (_stopped(t)) return;
        if ((e.statusCode == 401 || e.statusCode == 403) && !refreshedLink) {
          refreshedLink = true;
          await _refreshSignedDownloadLink(t);
          continue;
        }
        if (attempt >= _maxRetries) {
          throw Exception("HTTP ${e.statusCode}: ${e.message}");
        }
        _setStatus(t, "retrying");
        final delay = e.retryAfterSeconds ?? _retryDelays[attempt];
        await Future.delayed(Duration(seconds: delay.clamp(1, 120).toInt()));
        if (_stopped(t)) return;
        _setStatus(t, "downloading");
      } on http.ClientException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries)
          throw Exception("网络中断（重试${_maxRetries}次后仍失败）: $e");
        _setStatus(t, "retrying");
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, "downloading");
      } on SocketException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries)
          throw Exception("网络不通（重试${_maxRetries}次后仍失败）: $e");
        _setStatus(t, "retrying");
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, "downloading");
      } on TimeoutException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries) {
          throw Exception("下载超时（重试${_maxRetries}次后仍失败）: ${e.message ?? e}");
        }
        _setStatus(t, "retrying");
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, "downloading");
      }
    }
  }

  Future<void> _prepareTransfer(DownloadTask task, File dest) async {
    final client = http.Client();
    _trackTaskClient(task, client);
    Uri? resolved;
    String? fingerprint;
    int? length;
    task._etag = null;
    try {
      final response = await _sendDownloadRequest(task, client, task.downloadUrl,
          {'Range': 'bytes=0-0'}, onFinalUri: (uri) => resolved = uri);
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw DownloadHttpException(response.statusCode, '下载链接失效');
      }
      length = response.statusCode == 206 ? _parseContentRangeTotal(response.headers['content-range']) : response.contentLength;
      final tag = response.headers['etag'];
      if (response.statusCode >= 400 && response.statusCode != 416) {
        throw DownloadHttpException(response.statusCode, '无法确认远端文件', retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']));
      }
      if ((response.statusCode == 200 || response.statusCode == 206) && resolved != null) {
        fingerprint = downloadEntityFingerprint(resolved!, tag, length);
        if (fingerprint != null) task._etag = tag;
      }
      await response.stream.listen((_) {}).cancel();
    } finally {
      client.close();
      _untrackTaskClient(task, client);
    }
    final size = await dest.exists() ? await dest.length() : 0;
    final sameEntity = fingerprint != null && task.entityFingerprint == fingerprint;
    final control = File('${dest.path}.aria2');
    final ariaResume = sameEntity && await control.exists() && size > 0 && size <= length!;
    final streamResume = sameEntity && task.streamPrefix && !await control.exists() && size > 0 && size <= length!;
    final parts = sameEntity ? await _readParallelDownloadState(dest) : null;
    if (parts != null && parts.totalBytes == length && !ariaResume) {
      await _fallbackParallelToStream(task, dest, parts.parts, parts.totalBytes, 'verified-resume');
      task.streamPrefix = true;
    } else if (!ariaResume && !streamResume) {
      if (await dest.exists()) await dest.delete();
      await _deleteParallelDownloadState(dest);
      if (await control.exists()) await control.delete();
      task.receivedBytes = 0;
      task.streamPrefix = false;
    } else {
      task.streamPrefix = streamResume;
      task.receivedBytes = streamResume ? size : 0;
    }
    task.totalBytes = fingerprint != null ? length! : 0;
    task.entityFingerprint = fingerprint;
    await _saveTasks();
  }

  Future<void> _throttleDownload(int bytes) async {
    final limitKbps = await downloadSpeedLimitKbps;
    if (limitKbps <= 0) return;

    final limitBytesPerSecond = limitKbps * 1024;
    _speedWindowBytes += bytes;
    final now = DateTime.now();
    final elapsedMs = now.difference(_speedWindowStart).inMilliseconds;

    if (elapsedMs >= 1000) {
      _speedWindowStart = now;
      _speedWindowBytes = 0;
      return;
    }

    final expectedMs = (_speedWindowBytes * 1000 / limitBytesPerSecond).ceil();
    if (expectedMs > elapsedMs) {
      await Future.delayed(Duration(milliseconds: expectedMs - elapsedMs));
    }
  }

  File _parallelDownloadStateFile(File dest) =>
      File("${dest.path}.parallel.json");

  Future<bool> _hasParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    final tmp = File("${file.path}.tmp");
    return await file.exists() || await tmp.exists();
  }

  Future<List<_ParallelDownloadPart>> _parallelDownloadParts(
    File dest,
    int totalBytes,
  ) async {
    final state = await _readParallelDownloadState(dest);
    if (state != null && state.totalBytes == totalBytes) return state.parts;
    if (state != null) {
      await _deleteParallelDownloadState(dest);
    }

    final partSize = (totalBytes / _parallelDownloadMaxParts)
        .ceil()
        .clamp(_parallelDownloadMinPartSize, totalBytes)
        .toInt();
    final parts = <_ParallelDownloadPart>[];
    var start = 0;
    var index = 0;
    while (start < totalBytes) {
      final end = (start + partSize - 1).clamp(0, totalBytes - 1).toInt();
      parts.add(
        _ParallelDownloadPart(
          index: index,
          start: start,
          end: end,
          path: "${dest.path}.part_$index",
        ),
      );
      start = end + 1;
      index += 1;
    }
    await _writeParallelDownloadState(
      dest,
      _ParallelDownloadState(totalBytes: totalBytes, parts: parts),
    );
    return parts;
  }

  Future<_ParallelDownloadState?> _readParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    if (!await file.exists()) return null;
    try {
      final data = Map<String, dynamic>.from(
        const JsonDecoder().convert(await file.readAsString()) as Map,
      );
      final totalBytes = data["totalBytes"];
      final rawParts = data["parts"];
      if (totalBytes is! int || rawParts is! List) return null;
      final parts = <_ParallelDownloadPart>[];
      for (final rawPart in rawParts) {
        final part = Map<String, dynamic>.from(rawPart as Map);
        if (part['index'] != parts.length || part['path'] != '${dest.path}.part_${parts.length}') return null;
        parts.add(
          _ParallelDownloadPart(
            index: part["index"] as int,
            start: part["start"] as int,
            end: part["end"] as int,
            path: part["path"] as String,
          ),
        );
      }
      return _ParallelDownloadState(totalBytes: totalBytes, parts: parts);
    } catch (e) {
      LoggerService().warn("parallel download state invalid: ${dest.path}", e);
      return null;
    }
  }

  Future<void> _writeParallelDownloadState(
    File dest,
    _ParallelDownloadState state,
  ) async {
    final file = _parallelDownloadStateFile(dest);
    final tmp = File("${file.path}.tmp");
    await tmp.writeAsString(
      const JsonEncoder().convert({
        "version": 1,
        "totalBytes": state.totalBytes,
        "parts": state.parts
            .map(
              (part) => {
                "index": part.index,
                "start": part.start,
                "end": part.end,
                "path": part.path,
              },
            )
            .toList(),
      }),
    );
    try {
      await file.delete();
    } catch (_) {}
    await tmp.rename(file.path);
  }

  Future<int> _parallelDownloadedBytesForParts(
    List<_ParallelDownloadPart> parts,
  ) async {
    var downloaded = 0;
    for (final part in parts) {
      final file = File(part.path);
      if (!await file.exists()) continue;
      final size = await file.length();
      if (size > part.length) {
        try {
          await file.delete();
        } catch (_) {}
        continue;
      }
      downloaded += size;
    }
    return downloaded;
  }

  Future<void> _deleteParallelPartFiles(File dest) async {
    try {
      final parent = dest.parent;
      if (!await parent.exists()) return;
      final prefix = "${dest.path}.part_";
      await for (final entry in parent.list()) {
        if (entry is File && entry.path.startsWith(prefix)) {
          try {
            await entry.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<void> _discardParallelDownloadState(File dest) async {
    LoggerService().warn("discard parallel download state: ${dest.path}");
    try {
      if (await dest.exists()) await dest.delete();
    } catch (e) {
      LoggerService().warn("discard stale parallel download file failed: $e");
    }
    await _deleteParallelDownloadState(dest);
  }

  Future<int> _salvageParallelPrefix(
    File dest,
    List<_ParallelDownloadPart> parts,
  ) async {
    IOSink? sink;
    var salvaged = 0;
    try {
      sink = dest.openWrite(mode: FileMode.write);
      final ordered = parts.toList()
        ..sort((a, b) => a.start.compareTo(b.start));
      for (final part in ordered) {
        final file = File(part.path);
        if (!await file.exists()) break;
        final size = await file.length();
        if (size <= 0) break;
        if (size > part.length) {
          try {
            await file.delete();
          } catch (_) {}
          break;
        }
        await sink.addStream(file.openRead(0, size));
        salvaged += size;
        if (size < part.length) break;
      }
      await sink.flush();
      await sink.close();
      final actual = (await dest.exists()) ? await dest.length() : 0;
      if (actual != salvaged) {
        LoggerService().warn(
          "parallel prefix salvage size mismatch: expected=$salvaged actual=$actual",
        );
        return actual;
      }
      return salvaged;
    } catch (e) {
      LoggerService().warn("parallel prefix salvage failed: ${dest.path}", e);
      try {
        if (await dest.exists()) await dest.delete();
      } catch (_) {}
      return 0;
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
    }
  }

  Future<void> _fallbackParallelToStream(
    DownloadTask t,
    File dest,
    List<_ParallelDownloadPart> parts,
    int totalBytes,
    String reason, [
    Object? error,
  ]) async {
    final salvaged = await _salvageParallelPrefix(dest, parts);
    await _deleteParallelDownloadState(dest);
    t.receivedBytes = salvaged;
    t.totalBytes = totalBytes;
    t.progress = totalBytes > 0 ? salvaged / totalBytes : 0.0;
    LoggerService().warn(
      "parallel download fallback to stream: source=${_normalizedSourceType(t)} "
      "reason=$reason salvaged=$salvaged total=$totalBytes",
      error,
    );
    _emit();
  }

  Future<void> _deleteParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    try {
      await file.delete();
    } catch (_) {}
    try {
      await File("${file.path}.tmp").delete();
    } catch (_) {}
    await _deleteParallelPartFiles(dest);
  }

  Future<void> _deleteFileQuietly(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  String? _aria2AssetPath() {
    if (Platform.isWindows) return "assets/binaries/aria2c.exe";
    if (Platform.isLinux) return "assets/binaries/aria2c";
    if (Platform.isAndroid) return "assets/binaries/aria2c";
    return null;
  }

  String? _aria2FallbackAssetPath() {
    if (Platform.isWindows) {
      return "assets/binaries/aria2/windows-x64/aria2c.exe";
    }
    if (Platform.isLinux) return "assets/binaries/aria2/linux-x64/aria2c";
    if (Platform.isAndroid) {
      return "assets/binaries/aria2/android-aarch64/aria2c";
    }
    return null;
  }

  String _aria2FileName() => Platform.isWindows ? "aria2c.exe" : "aria2c";

  Future<ByteData?> _loadAria2Asset() async {
    for (final asset in [_aria2AssetPath(), _aria2FallbackAssetPath()]) {
      if (asset == null) continue;
      try {
        final data = await rootBundle.load(asset);
        LoggerService().info(
          "aria2 asset loaded: $asset size=${data.lengthInBytes}",
        );
        return data;
      } catch (_) {}
    }
    return null;
  }

  Future<String?> _getAria2Path() async {
    if (_aria2Path != null) return _aria2Path;
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isAndroid) {
      return null;
    }

    final data = await _loadAria2Asset();
    if (data == null) {
      LoggerService().warn(
        "aria2 asset unavailable for platform=${Platform.operatingSystem}",
      );
      return null;
    }

    final supportDir = await getApplicationSupportDirectory();
    final platformDir = Directory(
      "${supportDir.path}${Platform.pathSeparator}aria2"
      "${Platform.pathSeparator}${Platform.operatingSystem}",
    );
    await platformDir.create(recursive: true);
    final dest = File(
      "${platformDir.path}${Platform.pathSeparator}${_aria2FileName()}",
    );
    final assetBytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );

    var shouldWrite = !await dest.exists();
    if (!shouldWrite) {
      try {
        shouldWrite = await dest.length() != assetBytes.length;
      } catch (_) {
        shouldWrite = true;
      }
    }
    Future<void> installAsset() async {
      await dest.writeAsBytes(assetBytes, flush: true);
    }

    Future<void> chmodExecutable() async {
      if (!Platform.isLinux && !Platform.isAndroid) return;
      try {
        await Process.run(
          Platform.isAndroid ? "/system/bin/chmod" : "chmod",
          ["+x", dest.path],
        );
      } catch (_) {}
    }

    if (shouldWrite) await installAsset();
    await chmodExecutable();

    if (!await _checkAria2(dest.path)) {
      await installAsset();
      await chmodExecutable();
      if (!await _checkAria2(dest.path)) {
        LoggerService().warn("aria2 binary check failed: ${dest.path}");
        return null;
      }
    }

    _aria2Path = dest.path;
    return _aria2Path;
  }

  Future<bool> _checkAria2(String path) async {
    try {
      final invocation = _externalToolInvocation(path, ["--version"]);
      final result = await Process.run(
        invocation.$1,
        invocation.$2,
      ).timeout(const Duration(seconds: 5));
      final output = "${result.stdout}${result.stderr}";
      return result.exitCode == 0 && output.contains("aria2 version");
    } catch (e) {
      LoggerService().warn("aria2 version check failed", e);
      return false;
    }
  }

  (String, List<String>) _externalToolInvocation(
    String exe,
    List<String> args,
  ) {
    if (!Platform.isAndroid) return (exe, args);
    return ("/system/bin/linker64", [exe, ...args]);
  }

  Future<String?> _androidAria2CaCertificatePath(String aria2) async {
    if (!Platform.isAndroid) return null;
    final certDir = Directory("/system/etc/security/cacerts");
    if (!await certDir.exists()) {
      LoggerService().warn("Android CA directory not found for aria2");
      return null;
    }

    final files = <File>[];
    await for (final entry in certDir.list()) {
      if (entry is File) files.add(entry);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    if (files.isEmpty) {
      LoggerService().warn("Android CA directory is empty for aria2");
      return null;
    }

    final output = File(
      "${File(aria2).parent.path}${Platform.pathSeparator}ca-certificates.pem",
    );
    IOSink? sink;
    try {
      sink = output.openWrite(mode: FileMode.write);
      for (final file in files) {
        sink.add(await file.readAsBytes());
        sink.add(const Utf8Encoder().convert("\n"));
      }
      await sink.flush();
      await sink.close();
      return output.path;
    } catch (e) {
      LoggerService().warn("Android CA bundle setup failed for aria2", e);
      return null;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
    }
  }

  bool _canUseAria2Download(DownloadTask t) {
    final uri = Uri.tryParse(t.downloadUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
    if (uri.path.contains("/api/download/signed/")) return true;
    if (RegExp(r"(^|/)api/").hasMatch(uri.path)) {
      LoggerService().info(
        "aria2 download skipped: authenticated api url "
        "target=${_downloadLogTarget(uri)}",
      );
      return false;
    }
    return true;
  }

  String _downloadUserAgentForTask(DownloadTask t) {
    if (_normalizedSourceType(t) == "openlist") {
      return _browserDownloadUserAgent;
    }
    return _downloadUserAgent;
  }

  String _downloadUserAgentProfile(DownloadTask t) =>
      _normalizedSourceType(t) == "openlist" ? "browser" : "sena";

  List<int> _aria2SplitCandidates(DownloadTask t) {
    if (t._etag == null) return const [1];
    if (_normalizedSourceType(t) != "openlist") {
      return const [_parallelDownloadMaxParts];
    }
    if (t.totalBytes > 0 && t.totalBytes < _parallelDownloadMinSize) {
      return const [1];
    }
    return _openListAria2SplitCandidates;
  }

  bool _shouldRetryAria2WithLowerSplit(DownloadTask t, int split) =>
      _normalizedSourceType(t) == "openlist" && split > 1;

  Future<_Aria2DownloadTarget?> _resolveAria2DownloadTarget(
    DownloadTask t,
  ) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    Uri? finalUri;
    try {
      final resp = await _sendDownloadRequest(
        t,
        client,
        t.downloadUrl,
        {
          "Range": "bytes=0-0",
          "User-Agent": _downloadUserAgentForTask(t),
        },
        onFinalUri: (uri) => finalUri = uri,
      );
      final statusCode = resp.statusCode;
      final total = resp.statusCode == 206
          ? _parseContentRangeTotal(resp.headers["content-range"])
          : resp.contentLength;
      LoggerService().info(
        "aria2 target resolved: status=$statusCode "
        "ua=${_downloadUserAgentProfile(t)} "
        "target=${finalUri == null ? "-" : _downloadLogTarget(finalUri!)} "
        "contentLength=${resp.contentLength ?? 0} "
        "contentRange=${resp.headers["content-range"] ?? "-"} "
        "total=${total ?? 0}",
      );
      if (statusCode != 200) {
        await resp.stream.drain<void>();
      }
      if (statusCode == 401 || statusCode == 403) {
        throw DownloadHttpException(
          statusCode,
          "aria2 target probe HTTP $statusCode",
          retryAfterSeconds: _retryAfterSeconds(resp.headers["retry-after"]),
        );
      }
      if (statusCode != 200 && statusCode != 206) return null;
      final uri = finalUri;
      if (uri == null) return null;
      return _Aria2DownloadTarget(
        url: uri.toString(),
        totalBytes: total != null && total > 0 ? total : null,
      );
    } on DownloadHttpException {
      rethrow;
    } catch (e) {
      LoggerService().warn("aria2 target resolve failed", e);
      return null;
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  Future<bool> _attemptAria2(DownloadTask t, File dest) async {
    if (!_canUseAria2Download(t)) return false;

    final aria2 = await _getAria2Path();
    if (aria2 == null) return false;

    await dest.parent.create(recursive: true);
    final target = await _resolveAria2DownloadTarget(t);
    if (_stopped(t)) return true;
    if (target == null && _normalizedSourceType(t) == "openlist") {
      LoggerService().info(
        "aria2 download skipped: source=openlist final target unavailable",
      );
      return false;
    }
    final aria2Url = target?.url ?? t.downloadUrl;
    final totalHint = t.totalBytes > 0 ? t.totalBytes : target?.totalBytes;
    if (totalHint != null && totalHint > 0) {
      t.totalBytes = totalHint;
    }

    final splitCandidates = _aria2SplitCandidates(t);
    for (var index = 0; index < splitCandidates.length; index++) {
      final split = splitCandidates[index];
      final result = await _runAria2Download(
        t,
        dest,
        aria2,
        aria2Url,
        split: split,
        attemptIndex: index,
        attemptCount: splitCandidates.length,
      );
      if (result.stopped) return true;
      if (result.success) {
        if (t._etag != null) {
          // The external process cannot expose each range response's ETag to Dart.
          final verified = await _resolveAria2DownloadTarget(t);
          if (verified == null || verified.totalBytes != await dest.length()) {
            t.entityFingerprint = null;
            throw DownloadHttpException(412, '无法核对已下载文件，重新下载');
          }
        }
        return true;
      }
      final hasLowerSplit = index < splitCandidates.length - 1;
      if (result.retryWithLowerSplit && hasLowerSplit) {
        LoggerService().warn(
          "aria2 download retrying with lower split: "
          "source=${_normalizedSourceType(t)} split=$split "
          "nextSplit=${splitCandidates[index + 1]} "
          "status=${result.statusCode ?? "-"} "
          "received=${result.receivedBytes}",
        );
        continue;
      }
      if (result.processStarted) {
        await _discardAria2Partial(t, dest);
      }
      return false;
    }
    return false;
  }

  Future<void> _discardAria2Partial(
    DownloadTask t,
    File dest,
  ) async {
    // A failed external downloader can leave a sparse file; it is not a contiguous prefix.
    LoggerService().warn(
      "discard aria2 partial before Dart fallback",
    );
    if (await dest.exists()) await dest.delete();
    await _deleteAria2ControlFile(dest);
    t.receivedBytes = 0;
    t.progress = 0.0;
  }

  Future<_Aria2AttemptResult> _runAria2Download(
    DownloadTask t,
    File dest,
    String aria2,
    String aria2Url, {
    required int split,
    required int attemptIndex,
    required int attemptCount,
  }) async {
    final args = await _aria2DownloadArgs(
      t,
      dest,
      aria2,
      aria2Url,
      split: split,
      userAgent: _downloadUserAgentForTask(t),
    );
    final invocation = _externalToolInvocation(aria2, args);
    LoggerService().info(
      "aria2 download started: platform=${Platform.operatingSystem} "
      "source=${_normalizedSourceType(t)} split=$split "
      "attempt=${attemptIndex + 1}/$attemptCount "
      "ua=${_downloadUserAgentProfile(t)} exe=${invocation.$1} "
      "args=${_redactAria2Args(invocation.$2)}",
    );

    final Process proc;
    try {
      proc = await Process.start(invocation.$1, invocation.$2);
    } catch (e, stackTrace) {
      LoggerService().warn("aria2 process start failed", e, stackTrace);
      return _Aria2AttemptResult.failed(
        retryWithLowerSplit: false,
        processStarted: false,
        receivedBytes: t.receivedBytes,
        summary: e.toString(),
      );
    }

    t._downloadProcess = proc;
    t.headersReceived = true;
    final startedAt = DateTime.now();
    var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
    var lastStateSave = DateTime.now();
    var lastTraceLog = DateTime.now();
    var lastTraceBytes = t.receivedBytes;
    final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
    final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
    const notificationIntervalMs = 5000;
    final stdoutBytes = <int>[];
    final stderrBytes = <int>[];

    void appendOutput(List<int> target, List<int> chunk) {
      final remaining = 8192 - target.length;
      if (remaining <= 0) return;
      target.addAll(chunk.take(remaining));
    }

    void updateProgress({bool force = false}) {
      final now = DateTime.now();
      if (force ||
          now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
        lastUiEmit = now;
        _emit(save: false);
      }
      if (now.difference(lastStateSave).inMilliseconds >= stateSaveIntervalMs) {
        lastStateSave = now;
        _saveTasks();
      }
      final notifyElapsed = now.difference(t._lastNotifyTime).inMilliseconds;
      if (force || notifyElapsed >= notificationIntervalMs) {
        t._lastNotifyTime = now;
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: t.progress,
          receivedBytes: t.receivedBytes,
          totalBytes: t.totalBytes,
        );
      }
      final traceElapsed = now.difference(lastTraceLog).inMilliseconds;
      if (traceElapsed >= 10000) {
        final windowBytes = t.receivedBytes - lastTraceBytes;
        final windowSpeed = (windowBytes * 1000 / traceElapsed).round();
        LoggerService().info(
          "aria2 download trace: platform=${Platform.operatingSystem} "
          "split=$split received=${t.receivedBytes} total=${t.totalBytes} "
          "windowSpeed=$windowSpeed",
        );
        lastTraceLog = now;
        lastTraceBytes = t.receivedBytes;
      }
    }

    final progressReader = Aria2ProgressReader();
    final stdoutSub = proc.stdout.listen((d) {
      appendOutput(stdoutBytes, d);
      final sample = progressReader.add(d);
      if (sample == null || _stopped(t)) return;
      t.receivedBytes = sample.received;
      if (t.totalBytes <= 0) t.totalBytes = sample.total;
      t.speedBytesPerSecond = sample.speed;
      t.progress = t.totalBytes > 0 ? (sample.received / t.totalBytes).clamp(0.0, 1.0).toDouble() : 0;
      updateProgress();
    });
    final stderrSub = proc.stderr.listen((d) => appendOutput(stderrBytes, d));
    var exited = false;
    var exitCode = -1;
    unawaited(proc.exitCode.then((code) {
      exitCode = code;
      exited = true;
    }));

    try {
      try {
        await proc.stdin.close();
      } catch (_) {}
      updateProgress(force: true);

      while (!exited) {
        if (_stopped(t)) {
          proc.kill();
          return _Aria2AttemptResult.stopped();
        }
        await Future.delayed(const Duration(milliseconds: 500));
        updateProgress();
      }

      await stdoutSub.cancel();
      await stderrSub.cancel();
      updateProgress(force: true);
      if (_stopped(t)) return _Aria2AttemptResult.stopped();

      if (exitCode != 0) {
        final summary = _aria2OutputSummary(stdoutBytes, stderrBytes);
        final statusCode = _parseAria2HttpStatus(summary);
        final fileSize = await dest.exists() ? await dest.length() : 0;
        if (fileSize > 0) {
          t.receivedBytes = fileSize;
          if (t.totalBytes > 0) {
            t.progress = (fileSize / t.totalBytes).clamp(0.0, 1.0).toDouble();
          }
        }
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download failed: source=${_normalizedSourceType(t)} "
          "split=$split exit=$exitCode "
          "status=${statusCode ?? "-"} received=$fileSize "
          "retryLower=$retryWithLowerSplit "
          "${summary.isEmpty ? "" : "summary=$summary"}",
        );
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          statusCode: statusCode,
          receivedBytes: fileSize,
          summary: summary,
        );
      }

      final fileSize = await dest.exists() ? await dest.length() : 0;
      if (fileSize == 0) {
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download empty: source=${_normalizedSourceType(t)} "
          "split=$split retryLower=$retryWithLowerSplit",
        );
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          receivedBytes: 0,
        );
      }
      if (t.totalBytes > 0 && fileSize != t.totalBytes) {
        final retryWithLowerSplit = _shouldRetryAria2WithLowerSplit(t, split);
        LoggerService().warn(
          "aria2 download incomplete: source=${_normalizedSourceType(t)} "
          "split=$split expected=${t.totalBytes} actual=$fileSize "
          "retryLower=$retryWithLowerSplit",
        );
        t.receivedBytes = fileSize > t.totalBytes ? 0 : fileSize;
        if (fileSize > t.totalBytes) {
          try {
            await dest.delete();
          } catch (_) {}
          t.progress = 0.0;
        } else {
          t.progress = (fileSize / t.totalBytes).clamp(0.0, 1.0).toDouble();
        }
        if (!retryWithLowerSplit) await _deleteAria2ControlFile(dest);
        return _Aria2AttemptResult.failed(
          retryWithLowerSplit: retryWithLowerSplit,
          processStarted: true,
          receivedBytes: t.receivedBytes,
        );
      }
      t.receivedBytes = fileSize;
      if (t.totalBytes <= 0) t.totalBytes = fileSize;
      t.progress = 1.0;
      t.headersReceived = true;
      await _deleteParallelDownloadState(dest);
      await _deleteAria2ControlFile(dest);
      _emit();

      final elapsedMs = DateTime.now()
          .difference(startedAt)
          .inMilliseconds
          .clamp(1, 1 << 31);
      final avgSpeed = (fileSize * 1000 / elapsedMs).round();
      LoggerService().info(
        "aria2 download completed: source=${_normalizedSourceType(t)} "
        "split=$split bytes=$fileSize elapsedMs=$elapsedMs avgSpeed=$avgSpeed",
      );
      return _Aria2AttemptResult.succeeded();
    } finally {
      try {
        await stdoutSub.cancel();
      } catch (_) {}
      try {
        await stderrSub.cancel();
      } catch (_) {}
      if (identical(t._downloadProcess, proc)) t._downloadProcess = null;
    }
  }

  Future<List<String>> _aria2DownloadArgs(
    DownloadTask t,
    File dest,
    String aria2,
    String downloadUrl, {
    required int split,
    required String userAgent,
  }) async {
    final args = <String>[
      ...aria2HttpOnlyArguments,
      if (t._etag != null) '--header=If-Match: ${t._etag}',
      "--continue=${t._etag != null}",
      "--allow-overwrite=true",
      "--auto-file-renaming=false",
      "--file-allocation=none",
      "--max-tries=${t._etag == null ? 1 : 5}",
      "--retry-wait=2",
      "--timeout=${_downloadIdleTimeout.inSeconds}",
      "--connect-timeout=${_downloadConnectTimeout.inSeconds}",
      "--summary-interval=1",
      "--human-readable=false",
      "--enable-color=false",
      "--console-log-level=warn",
      "--show-console-readout=true",
      "--download-result=hide",
      "--user-agent=$userAgent",
      "--split=$split",
      "--max-connection-per-server=$split",
      "--dir=${dest.parent.path}",
      "--out=${_safeName(dest.path)}",
    ];
    String? caCertificate;
    if (Platform.isAndroid) {
      caCertificate = await _androidAria2CaCertificatePath(aria2);
      if (caCertificate == null) {
        LoggerService().warn(
          "aria2 Android CA bundle unavailable; retaining certificate verification",
        );
      }
    }
    args.addAll(aria2CertificateArguments(caCertificate));
    if (split > 1) {
      args.add("--min-split-size=32M");
      args.add("--stream-piece-selector=inorder");
    }
    final limitKbps = await downloadSpeedLimitKbps;
    if (limitKbps > 0) args.add("--max-download-limit=${limitKbps}K");
    args.add(downloadUrl);
    return args;
  }

  List<String> _redactAria2Args(List<String> args) {
    return args.map((arg) {
      final uri = Uri.tryParse(arg);
      if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
        return _downloadLogTarget(uri);
      }
      if (arg.toLowerCase().startsWith("--header=")) {
        return "--header=[REDACTED]";
      }
      if (arg.startsWith("--user-agent=")) {
        return arg == "--user-agent=$_browserDownloadUserAgent"
            ? "--user-agent=[browser]"
            : "--user-agent=[sena]";
      }
      return arg;
    }).toList();
  }

  String _aria2OutputSummary(List<int> stdoutBytes, List<int> stderrBytes) {
    final raw = utf8.decode(
      [...stderrBytes, ...stdoutBytes],
      allowMalformed: true,
    );
    final redacted = raw
        .replaceAll(RegExp(r"https?://\S+"), "[URL]")
        .replaceAll(RegExp(r"\s+"), " ")
        .trim();
    if (redacted.length <= 600) return redacted;
    return "${redacted.substring(0, 600)}...";
  }

  int? _parseAria2HttpStatus(String output) {
    final patterns = [
      RegExp(r"\bstatus=(\d{3})\b", caseSensitive: false),
      RegExp(r"\bHTTP(?:/\d(?:\.\d)?)?\s+(\d{3})\b", caseSensitive: false),
    ];
    for (final pattern in patterns) {
      final matches = pattern.allMatches(output).toList();
      if (matches.isNotEmpty) {
        return int.tryParse(matches.last.group(1)!);
      }
    }
    return null;
  }

  Future<void> _deleteAria2ControlFile(File dest) async {
    try {
      await File("${dest.path}.aria2").delete();
    } catch (_) {}
  }

  Future<void> _attempt(DownloadTask t, File dest) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    IOSink? sink;
    try {
      final headers = <String, String>{
        "User-Agent": _downloadUserAgentForTask(t),
      };

      if (t.receivedBytes > 0) {
        headers["Range"] = "bytes=${t.receivedBytes}-";
      }

      final resp = await _sendDownloadRequest(t, client, t.downloadUrl, headers);
      t.headersReceived = true;
      _emit();
      LoggerService().info(
        "download response: status=${resp.statusCode} "
        "ua=${_downloadUserAgentProfile(t)} "
        "contentLength=${resp.contentLength ?? 0} "
        "contentRange=${resp.headers["content-range"] ?? "-"} "
        "acceptRanges=${resp.headers["accept-ranges"] ?? "-"}",
      );

      // 416 = Range not satisfiable → already complete
      if (resp.statusCode == 416) {
        if (t.totalBytes > 0 && t.receivedBytes >= t.totalBytes) return;
        // Reset and retry
        t.receivedBytes = 0;
        t.totalBytes = 0;
        throw http.ClientException("Range not satisfiable");
      }

      if (resp.statusCode != 200 && resp.statusCode != 206) {
        throw DownloadHttpException(
          resp.statusCode,
          "HTTP ${resp.statusCode}",
          retryAfterSeconds: _retryAfterSeconds(resp.headers["retry-after"]),
        );
      }

      if (t._etag != null && resp.headers['etag'] != t._etag ||
          resp.statusCode == 206 && !_validStreamRange(resp.headers['content-range'], t.receivedBytes, t.totalBytes)) {
        t.entityFingerprint = null;
        throw DownloadHttpException(412, '远端文件已变更，重新下载');
      }

      // Server doesn't support Range → reset
      if (t.receivedBytes > 0 && resp.statusCode != 206) {
        t.receivedBytes = 0;
        t.totalBytes = 0;
      }

      // Track total size
      final int cl = (resp.contentLength ?? 0) as int;
      final int total = t.receivedBytes + cl;
      if (total > 0) t.totalBytes = total;

      // Stream to file
      int received = t.receivedBytes;
      final downloadStartedAt = DateTime.now();
      final speedLimitEnabled = await downloadSpeedLimitKbps > 0;
      var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
      var lastStateSave = DateTime.now();
      var lastTraceLog = DateTime.now();
      var lastTraceBytes = received;
      var traceChunks = 0;
      var traceSmallChunks = 0;
      final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
      final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
      const notificationIntervalMs = 5000;
      const writeBufferThreshold = 1024 * 1024;
      final writeBuffer = BytesBuilder(copy: false);
      void flushWriteBuffer() {
        if (writeBuffer.length == 0) return;
        sink?.add(writeBuffer.takeBytes());
      }

      sink = dest.openWrite(mode: t.receivedBytes > 0 ? FileMode.append : FileMode.write);
      t.streamPrefix = true;

      var gotFirstChunk = false;
      await for (final List<int> chunk in resp.stream.timeout(
        _downloadIdleTimeout,
        onTimeout: (sink) {
          sink.addError(
            TimeoutException("下载连接长时间没有收到数据", _downloadIdleTimeout),
          );
        },
      )) {
        if (!gotFirstChunk) {
          gotFirstChunk = true;
          LoggerService().info("download first chunk: ${chunk.length} bytes");
        }
        if (speedLimitEnabled) {
          await _throttleDownload(chunk.length);
        }
        writeBuffer.add(chunk);
        if (writeBuffer.length >= writeBufferThreshold) {
          flushWriteBuffer();
        }
        received += chunk.length;
        t.receivedBytes = received;
        traceChunks += 1;
        if (chunk.length < 32 * 1024) traceSmallChunks += 1;
        // Calculate speed every ~1 second
        final now = DateTime.now();
        final elapsed = now.difference(t._lastSpeedTime).inMilliseconds;
        if (elapsed >= 1000) {
          t.speedBytesPerSecond = ((received - t._lastBytes) / elapsed * 1000)
              .round();
          t._lastBytes = received;
          t._lastSpeedTime = now;
        }
        t.progress = t.totalBytes > 0 ? received / t.totalBytes : 0.0;
        if (now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
          lastUiEmit = now;
          _emit(save: false);
        }
        if (now.difference(lastStateSave).inMilliseconds >=
            stateSaveIntervalMs) {
          lastStateSave = now;
          _saveTasks();
        }
        // Android notification updates cross the platform channel; keep them sparse.
        final notifyElapsed = now.difference(t._lastNotifyTime).inMilliseconds;
        if (notifyElapsed >= notificationIntervalMs) {
          t._lastNotifyTime = now;
          NotificationService().showDownloadProgress(
            id: t.gameId,
            gameName: t.gameName,
            progress: t.progress,
            receivedBytes: received,
            totalBytes: t.totalBytes,
          );
        }
        final traceElapsed = now.difference(lastTraceLog).inMilliseconds;
        if (traceElapsed >= 10000) {
          final windowBytes = received - lastTraceBytes;
          final windowSpeed = (windowBytes * 1000 / traceElapsed).round();
          LoggerService().info(
            "download trace: platform=${Platform.operatingSystem} "
            "received=$received total=${t.totalBytes} "
            "windowSpeed=$windowSpeed chunks=$traceChunks "
            "smallChunks=$traceSmallChunks buffered=${writeBuffer.length}",
          );
          lastTraceLog = now;
          lastTraceBytes = received;
          traceChunks = 0;
          traceSmallChunks = 0;
        }
      }
      // Tell UI we're done downloading before slow disk flush
      flushWriteBuffer();
      t.progress = 1.0;
      _emit();
      await sink.flush();
      await sink.close();

      // Validate disk
      final fileSize = await dest.length();
      if (t.totalBytes > 0 && fileSize != t.totalBytes) {
        t.receivedBytes = 0;
        t.totalBytes = 0;
        try {
          await dest.delete();
        } catch (_) {}
        await _deleteParallelDownloadState(dest);
        throw Exception("文件不完整: 预期${t.totalBytes}B 实际${fileSize}B");
      }
      if (fileSize == 0) {
        throw Exception("未收到任何数据");
      }
      // Sync counter
      if (t.receivedBytes != fileSize) t.receivedBytes = fileSize;
      await _deleteParallelDownloadState(dest);
      final elapsedMs = DateTime.now()
          .difference(downloadStartedAt)
          .inMilliseconds
          .clamp(1, 1 << 31);
      final avgSpeed = (fileSize * 1000 / elapsedMs).round();
      LoggerService().info(
        "download completed: bytes=$fileSize elapsedMs=$elapsedMs avgSpeed=$avgSpeed",
      );
    } finally {
      // Ensure data is flushed to disk before returning
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
      // Small delay for Android filesystem to update metadata
      if (Platform.isAndroid)
        await Future.delayed(const Duration(milliseconds: 200));
      client.close();
      _untrackTaskClient(t, client);
      // Sync counter with actual file size (critical for resume)
      try {
        final actualSize = await dest.length();
        if (actualSize > 0) t.receivedBytes = actualSize;
        if (t.totalBytes > 0 && actualSize >= t.totalBytes)
          t.receivedBytes = t.totalBytes;
      } catch (_) {}
      // Save task state immediately so resume has correct receivedBytes
      if (t.status == "paused") _saveTasks();
    }
  }

  Future<bool> _attemptParallel(DownloadTask t, File dest) async {
    final hasParallelState = await _hasParallelDownloadState(dest);
    if (await downloadSpeedLimitKbps > 0) return false;
    if (_normalizedSourceType(t) == "openlist") {
      if (hasParallelState) {
        final state = await _readParallelDownloadState(dest);
        if (state != null) {
          await _fallbackParallelToStream(
            t,
            dest,
            state.parts,
            state.totalBytes,
            "openlist-stream",
          );
        } else {
          await _discardParallelDownloadState(dest);
          t.receivedBytes = 0;
          t.totalBytes = 0;
          t.progress = 0.0;
        }
      }
      LoggerService().info(
        "parallel download skipped: source=openlist mode=stream",
      );
      return false;
    }
    if (t.receivedBytes > 0 && !hasParallelState) {
      return false;
    }

    final probe = await _probeParallelDownload(t);
    if (probe == null || probe.totalBytes < _parallelDownloadMinSize) {
      if (hasParallelState) {
        final state = await _readParallelDownloadState(dest);
        if (state != null) {
          await _fallbackParallelToStream(
            t,
            dest,
            state.parts,
            state.totalBytes,
            probe == null ? "probe-unavailable" : "file-too-small",
          );
        } else {
          await _discardParallelDownloadState(dest);
          t.receivedBytes = 0;
          t.totalBytes = 0;
          t.progress = 0.0;
        }
      }
      return false;
    }

    if (await dest.exists()) {
      try {
        await dest.delete();
      } catch (_) {}
    }

    final parts = await _parallelDownloadParts(dest, probe.totalBytes);
    var downloaded = await _parallelDownloadedBytesForParts(parts);
    if (downloaded >= probe.totalBytes) {
      await _mergeParallelParts(t, dest, parts, probe.totalBytes);
      return true;
    }

    t.headersReceived = true;
    t.totalBytes = probe.totalBytes;
    t.receivedBytes = downloaded;
    t.progress = downloaded / probe.totalBytes;
    _emit();

    var concurrency = _initialParallelConcurrency(parts.length);
    LoggerService().info(
      "parallel download started: source=${_normalizedSourceType(t)} "
      "parts=${parts.length} concurrency=$concurrency "
      "total=${probe.totalBytes} received=$downloaded",
    );

    final startedAt = DateTime.now();
    var rateLimitedAtOne = 0;
    var transientRetriesAtOne = 0;
    var lastTransientProgress = -1;
    var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
    var lastStateSave = DateTime.now();
    var lastTraceLog = DateTime.now();
    var lastTraceBytes = downloaded;
    var traceChunks = 0;
    var traceSmallChunks = 0;
    final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
    final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
    const notificationIntervalMs = 5000;

    void recordBytes(int bytes) {
      downloaded += bytes;
      t.receivedBytes = downloaded;
      final now = DateTime.now();
      final elapsed = now.difference(t._lastSpeedTime).inMilliseconds;
      if (elapsed >= 1000) {
        t.speedBytesPerSecond =
            ((downloaded - t._lastBytes) / elapsed * 1000).round();
        t._lastBytes = downloaded;
        t._lastSpeedTime = now;
      }
      t.progress = t.totalBytes > 0 ? downloaded / t.totalBytes : 0.0;
      traceChunks += 1;
      if (bytes < 32 * 1024) traceSmallChunks += 1;

      if (now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
        lastUiEmit = now;
        _emit(save: false);
      }
      if (now.difference(lastStateSave).inMilliseconds >=
          stateSaveIntervalMs) {
        lastStateSave = now;
        _saveTasks();
      }
      final notifyElapsed = now.difference(t._lastNotifyTime).inMilliseconds;
      if (notifyElapsed >= notificationIntervalMs) {
        t._lastNotifyTime = now;
        NotificationService().showDownloadProgress(
          id: t.gameId,
          gameName: t.gameName,
          progress: t.progress,
          receivedBytes: downloaded,
          totalBytes: t.totalBytes,
        );
      }
      final traceElapsed = now.difference(lastTraceLog).inMilliseconds;
      if (traceElapsed >= 10000) {
        final windowBytes = downloaded - lastTraceBytes;
        final windowSpeed = (windowBytes * 1000 / traceElapsed).round();
        LoggerService().info(
          "parallel download trace: platform=${Platform.operatingSystem} "
          "received=$downloaded total=${t.totalBytes} "
          "windowSpeed=$windowSpeed chunks=$traceChunks "
          "smallChunks=$traceSmallChunks",
        );
        lastTraceLog = now;
        lastTraceBytes = downloaded;
        traceChunks = 0;
        traceSmallChunks = 0;
      }
    }

    while (!_stopped(t)) {
      final pending = await _pendingParallelDownloadParts(parts);
      if (pending.isEmpty) break;
      final waveConcurrency = pending.length.clamp(1, concurrency).toInt();
      LoggerService().info(
        "parallel download wave: source=${_normalizedSourceType(t)} "
        "concurrency=$waveConcurrency pending=${pending.length} "
        "received=$downloaded total=${t.totalBytes}",
      );

      try {
        await _downloadParallelWave(t, pending, waveConcurrency, recordBytes);
        rateLimitedAtOne = 0;
        transientRetriesAtOne = 0;
        lastTransientProgress = downloaded;
      } on _ParallelDownloadUnsupported catch (e) {
        LoggerService().warn(
          "parallel download unsupported; fallback to stream",
          e,
        );
        await _fallbackParallelToStream(
          t,
          dest,
          parts,
          probe.totalBytes,
          "unsupported",
          e,
        );
        return false;
      } on DownloadHttpException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        if (_isAdaptiveParallelStatus(e.statusCode)) {
          final nextConcurrency = _reduceParallelConcurrency(concurrency);
          if (nextConcurrency < concurrency) {
            LoggerService().warn(
              "parallel download throttled: source=${_normalizedSourceType(t)} "
              "status=${e.statusCode} concurrency=$concurrency -> $nextConcurrency "
              "received=$downloaded total=${probe.totalBytes}",
            );
            concurrency = nextConcurrency;
            await Future.delayed(_adaptiveParallelRetryDelay(e));
            continue;
          }
          if (e.statusCode == 429) {
            rateLimitedAtOne += 1;
            if (rateLimitedAtOne <= _parallelDownloadMax429RetriesAtOne) {
              LoggerService().warn(
                "parallel download rate limited at concurrency=1; retrying "
                "$rateLimitedAtOne/$_parallelDownloadMax429RetriesAtOne "
                "received=$downloaded total=${probe.totalBytes}",
                e,
              );
              await Future.delayed(_adaptiveParallelRetryDelay(e));
              continue;
            }
          }
          await _fallbackParallelToStream(
            t,
            dest,
            parts,
            probe.totalBytes,
            "http-${e.statusCode}",
            e,
          );
          return false;
        }
        rethrow;
      } on TimeoutException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download timeout; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download timeout at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn("parallel download timeout; fallback to stream", e);
        await _fallbackParallelToStream(
          t,
          dest,
          parts,
          probe.totalBytes,
          "timeout",
          e,
        );
        return false;
      } on SocketException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download socket error; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download socket error at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn(
          "parallel download socket error; fallback to stream",
          e,
        );
        await _fallbackParallelToStream(
          t,
          dest,
          parts,
          probe.totalBytes,
          "socket",
          e,
        );
        return false;
      } on http.ClientException catch (e) {
        downloaded = await _parallelDownloadedBytesForParts(parts);
        _updateParallelProgress(t, downloaded, probe.totalBytes);
        final nextConcurrency = _reduceParallelConcurrency(concurrency);
        if (nextConcurrency < concurrency) {
          LoggerService().warn(
            "parallel download client error; reducing concurrency: "
            "$concurrency -> $nextConcurrency",
            e,
          );
          concurrency = nextConcurrency;
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (downloaded > lastTransientProgress) {
          transientRetriesAtOne = 0;
          lastTransientProgress = downloaded;
        }
        transientRetriesAtOne += 1;
        if (transientRetriesAtOne <= _parallelDownloadMaxTransientRetriesAtOne) {
          LoggerService().warn(
            "parallel download client error at concurrency=1; retrying "
            "$transientRetriesAtOne/$_parallelDownloadMaxTransientRetriesAtOne",
            e,
          );
          await Future.delayed(const Duration(milliseconds: 1200));
          continue;
        }
        LoggerService().warn(
          "parallel download client error; fallback to stream",
          e,
        );
        await _fallbackParallelToStream(
          t,
          dest,
          parts,
          probe.totalBytes,
          "client",
          e,
        );
        return false;
      }
    }

    if (_stopped(t)) {
      await _saveTasks();
      return true;
    }

    downloaded = await _parallelDownloadedBytesForParts(parts);
    if (downloaded != probe.totalBytes) {
      throw http.ClientException(
        "parallel download incomplete: expected=${probe.totalBytes} actual=$downloaded",
      );
    }

    await _mergeParallelParts(t, dest, parts, probe.totalBytes);
    final elapsedMs = DateTime.now()
        .difference(startedAt)
        .inMilliseconds
        .clamp(1, 1 << 31);
    final avgSpeed = (probe.totalBytes * 1000 / elapsedMs).round();
    LoggerService().info(
      "parallel download completed: bytes=${probe.totalBytes} "
      "elapsedMs=$elapsedMs avgSpeed=$avgSpeed parts=${parts.length}",
    );
    return true;
  }

  String _normalizedSourceType(DownloadTask t) {
    final sourceType = t.sourceType.trim().toLowerCase();
    return sourceType.isEmpty ? "local" : sourceType;
  }

  int _initialParallelConcurrency(int partCount) {
    return partCount.clamp(1, _parallelDownloadMaxParts).toInt();
  }

  int _reduceParallelConcurrency(int current) {
    if (current <= 1) return 1;
    final next = current ~/ 2;
    return next < 1 ? 1 : next;
  }

  bool _isAdaptiveParallelStatus(int statusCode) =>
      const {403, 429, 500, 502, 503, 504}.contains(statusCode);

  Duration _adaptiveParallelRetryDelay(DownloadHttpException error) {
    final seconds = error.retryAfterSeconds ?? (error.statusCode == 429 ? 2 : 1);
    return Duration(seconds: seconds.clamp(1, 30).toInt());
  }

  void _updateParallelProgress(DownloadTask t, int downloaded, int totalBytes) {
    t.headersReceived = true;
    t.totalBytes = totalBytes;
    t.receivedBytes = downloaded;
    t.progress = totalBytes > 0 ? downloaded / totalBytes : 0.0;
    _emit(save: false);
  }

  Future<List<_ParallelDownloadPart>> _pendingParallelDownloadParts(
    List<_ParallelDownloadPart> parts,
  ) async {
    final pending = <_ParallelDownloadPart>[];
    for (final part in parts) {
      final file = File(part.path);
      final existing = await file.exists() ? await file.length() : 0;
      if (existing >= part.length) continue;
      pending.add(part);
    }
    return pending;
  }

  Future<void> _downloadParallelWave(
    DownloadTask t,
    List<_ParallelDownloadPart> pending,
    int concurrency,
    void Function(int bytes) onBytes,
  ) async {
    var nextIndex = 0;
    var stopScheduling = false;
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> worker() async {
      while (!_stopped(t) && !stopScheduling) {
        final index = nextIndex;
        if (index >= pending.length) return;
        nextIndex += 1;
        try {
          await _downloadParallelPart(t, pending[index], onBytes);
        } catch (e, stackTrace) {
          stopScheduling = true;
          firstError ??= e;
          firstStackTrace ??= stackTrace;
          _closeTaskClients(t);
          return;
        }
      }
    }

    final workerCount = pending.length.clamp(0, concurrency).toInt();
    if (workerCount <= 0) return;
    await Future.wait(List.generate(workerCount, (_) => worker()));
    if (firstError != null) {
      Error.throwWithStackTrace(
        firstError!,
        firstStackTrace ?? StackTrace.current,
      );
    }
  }

  Future<_ParallelDownloadProbe?> _probeParallelDownload(DownloadTask t) async {
    if (_normalizedSourceType(t) == "openlist") {
      return _probeParallelDownloadWithHead(t);
    }

    final client = http.Client();
    _trackTaskClient(t, client);
    try {
      final resp = await _sendDownloadRequest(
        t,
        client,
        t.downloadUrl,
        {"Range": "bytes=0-0"},
      );
      LoggerService().info(
        "parallel probe response: status=${resp.statusCode} "
        "contentLength=${resp.contentLength ?? 0} "
        "contentRange=${resp.headers["content-range"] ?? "-"} "
        "acceptRanges=${resp.headers["accept-ranges"] ?? "-"}",
      );
      if (resp.statusCode != 206) {
        await resp.stream.drain<void>();
        return null;
      }
      await resp.stream.drain<void>();
      final total = _parseContentRangeTotal(resp.headers["content-range"]);
      if (total == null || total <= 0) return null;
      return _ParallelDownloadProbe(totalBytes: total);
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  Future<_ParallelDownloadProbe?> _probeParallelDownloadWithHead(
    DownloadTask t,
  ) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    try {
      final resp = await _sendDownloadRequest(
        t,
        client,
        t.downloadUrl,
        const {},
        method: "HEAD",
      );
      final contentLength = resp.contentLength ?? 0;
      final acceptRanges = resp.headers["accept-ranges"] ?? "";
      LoggerService().info(
        "parallel head probe response: source=${_normalizedSourceType(t)} "
        "status=${resp.statusCode} contentLength=$contentLength "
        "acceptRanges=${acceptRanges.isEmpty ? "-" : acceptRanges}",
      );
      await resp.stream.drain<void>();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "headStatus=${resp.statusCode}",
        );
        return null;
      }
      if (!acceptRanges.toLowerCase().contains("bytes")) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "acceptRanges=${acceptRanges.isEmpty ? "-" : acceptRanges}",
        );
        return null;
      }
      if (contentLength <= 0) {
        LoggerService().info(
          "parallel download skipped: source=${_normalizedSourceType(t)} "
          "contentLength=$contentLength",
        );
        return null;
      }
      return _ParallelDownloadProbe(totalBytes: contentLength);
    } finally {
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  int? _parseContentRangeTotal(String? value) {
    if (value == null) return null;
    final match = RegExp(r"^bytes\s+\d+-\d+/(\d+)$").firstMatch(value.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  bool _validStreamRange(String? value, int start, int total) {
    final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(value ?? '');
    return match != null && total > 0 && int.tryParse(match[1]!) == start &&
        int.tryParse(match[2]!) == total - 1 && int.tryParse(match[3]!) == total;
  }

  Future<void> _downloadParallelPart(
    DownloadTask t,
    _ParallelDownloadPart part,
    void Function(int bytes) onBytes,
  ) async {
    final file = File(part.path);
    var existing = await file.exists() ? await file.length() : 0;
    if (existing > part.length) {
      try {
        await file.delete();
      } catch (_) {}
      existing = 0;
    }
    if (existing == part.length) return;

    final client = http.Client();
    _trackTaskClient(t, client);
    IOSink? sink;
    try {
      final start = part.start + existing;
      final resp = await _sendDownloadRequest(
        t,
        client,
        t.downloadUrl,
        {"Range": "bytes=$start-${part.end}"},
      );
      if (resp.statusCode == 416 && existing == part.length) return;
      if (resp.statusCode != 206) {
        if (resp.statusCode == 200) {
          throw _ParallelDownloadUnsupported(
            "range ignored for part=${part.index}",
          );
        }
        throw DownloadHttpException(
          resp.statusCode,
          "parallel part ${part.index} failed: HTTP ${resp.statusCode}",
          retryAfterSeconds: _retryAfterSeconds(resp.headers["retry-after"]),
        );
      }

      final contentRange = resp.headers["content-range"];
      if (!_contentRangeMatchesPart(contentRange, start, part.end)) {
        throw _ParallelDownloadUnsupported(
          "unexpected content range for part=${part.index}: $contentRange",
        );
      }

      sink = file.openWrite(
        mode: existing > 0 ? FileMode.append : FileMode.write,
      );
      await for (final chunk in resp.stream.timeout(
        _downloadIdleTimeout,
        onTimeout: (sink) {
          sink.addError(
            TimeoutException("下载连接长时间没有收到数据", _downloadIdleTimeout),
          );
        },
      )) {
        if (_stopped(t)) return;
        sink.add(chunk);
        onBytes(chunk.length);
      }
      await sink.flush();
      await sink.close();

      final actual = await file.length();
      if (actual != part.length) {
        throw http.ClientException(
          "parallel part ${part.index} incomplete: expected=${part.length} actual=$actual",
        );
      }
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
      client.close();
      _untrackTaskClient(t, client);
    }
  }

  bool _contentRangeMatchesPart(String? value, int start, int end) {
    if (value == null) return false;
    final match = RegExp(
      r"^bytes\s+(\d+)-(\d+)/(\d+)$",
    ).firstMatch(value.trim());
    if (match == null) return false;
    return int.tryParse(match.group(1)!) == start &&
        int.tryParse(match.group(2)!) == end;
  }

  Future<void> _mergeParallelParts(
    DownloadTask t,
    File dest,
    List<_ParallelDownloadPart> parts,
    int totalBytes,
  ) async {
    IOSink? sink;
    try {
      sink = dest.openWrite(mode: FileMode.write);
      for (final part in parts) {
        if (_stopped(t)) return;
        final file = File(part.path);
        if (!await file.exists() || await file.length() != part.length) {
          throw http.ClientException(
            "parallel part ${part.index} missing before merge",
          );
        }
        await sink.addStream(file.openRead());
      }
      await sink.flush();
      await sink.close();
      final size = await dest.length();
      if (size != totalBytes) {
        throw http.ClientException(
          "parallel merge incomplete: expected=$totalBytes actual=$size",
        );
      }
      t.receivedBytes = size;
      t.totalBytes = totalBytes;
      t.progress = 1.0;
      _emit();
      await _deleteParallelDownloadState(dest);
    } finally {
      try {
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
    }
  }

  Future<http.StreamedResponse> _sendDownloadRequest(
    DownloadTask task,
    http.Client client,
    String url,
    Map<String, String> baseHeaders, {
    String method = "GET",
    void Function(Uri uri)? onFinalUri,
  }) async {
    var current = Uri.parse(url);

    for (var redirectCount = 0; redirectCount < 8; redirectCount++) {
      final req = http.Request(method, current)..followRedirects = false;
      req.headers.addAll(baseHeaders);
      if (task._etag != null) req.headers['If-Match'] = task._etag!;
      req.headers.removeWhere((key, _) => key.toLowerCase() == "authorization");
      req.headers.addAll(task.headersForUrl(current.toString()));
      req.headers.putIfAbsent("User-Agent", () => _downloadUserAgent);
      req.headers.putIfAbsent("Accept", () => "*/*");

      LoggerService().info(
        "download request[$redirectCount]: $method ${_downloadLogTarget(current)} "
        "range=${req.headers["Range"] ?? "-"} "
        "auth=${req.headers.containsKey("Authorization")}",
      );
      final resp = await client
          .send(req)
          .timeout(
            _downloadConnectTimeout,
            onTimeout: () => throw TimeoutException(
              "连接下载地址超时: ${_downloadLogTarget(current)}",
              _downloadConnectTimeout,
            ),
          );

      if (resp.statusCode >= 300 && resp.statusCode < 400) {
        final location = resp.headers["location"];
        await resp.stream.drain<void>();
        if (location == null || location.trim().isEmpty) {
          throw Exception("下载重定向缺少 Location: HTTP ${resp.statusCode}");
        }
        final next = current.resolve(location.trim());
        if (serverOrigin(next.toString()) == null ||
            (current.scheme == "https" && next.scheme != "https")) {
          throw DownloadHttpException(502, "拒绝不安全的下载重定向");
        }
        LoggerService().info(
          "download redirect[$redirectCount]: HTTP ${resp.statusCode} "
          "${_downloadLogTarget(current)} -> ${_downloadLogTarget(next)}",
        );
        current = next;
        continue;
      }

      LoggerService().info(
        "download final[$redirectCount]: $method HTTP ${resp.statusCode} ${_downloadLogTarget(current)}",
      );
      if (task._etag != null && (resp.statusCode == 200 || resp.statusCode == 206)) {
        final size = resp.statusCode == 206 ? _parseContentRangeTotal(resp.headers['content-range']) : resp.contentLength;
        if (downloadEntityFingerprint(current, resp.headers['etag'], size) != task.entityFingerprint) {
          task.entityFingerprint = null;
          throw DownloadHttpException(412, '远端文件已变更，重新下载');
        }
      }
      onFinalUri?.call(current);
      return resp;
    }

    throw Exception("下载重定向次数过多");
  }

  String _downloadLogTarget(Uri uri) {
    final port = uri.hasPort ? ":${uri.port}" : "";
    return "${uri.scheme}://${uri.host}$port";
  }

  // ── extract (desktop only) ──

  Future<void> _inspectArchive(
    String exe,
    String filePath, {
    String? password,
    String? injectionAppId,
    void Function(String, bool)? onEntry,
  }) async {
    final listing = await _runTool(
      exe,
      ["l", "-slt", "-ba", "-bd", "-sccUTF-8", password == null ? "-p-" : "-p$password", "--", filePath],
      timeout: Platform.isAndroid ? 120 : 300,
      injectionAppId: injectionAppId,
      tolerateWarnings: false,
      completeListing: true,
    );
    validateArchiveListing(listing.output, onEntry: onEntry);
  }

  Future<void> _extract(
    String filePath,
    String outDir,
    String gameDir, [
    void Function(double)? onProgress,
    String? password,
    DownloadTask? task,
  ]) async {
    void checkCancellation() {
      if (task != null && _stopped(task))
        throw const ArchiveSafetyException("文件写入已取消");
    }
    checkCancellation();
    final String exe;
    try {
      exe = await _getSevenZipPath();
    } catch (e) {
      throw Exception("解压组件未就绪: $e");
    }
    var extractTimeout = 1800;
    try {
      extractTimeout = _extractTimeoutSeconds(await File(filePath).length());
    } catch (_) {}
    await _inspectArchive(exe, filePath, password: password);
    checkCancellation();
    final outputTree = await SafeFileTree.open(outDir);
    final finalDir = await outputTree.checkedPath(gameDir);
    final extractTempDir =
        (await Directory(outputTree.root).createTemp(".sena_tmp_")).path;
    try {
      final args = ["x", "-y", "-p-", "-sccUTF-8", "-o$extractTempDir", "--", filePath];
      if (password != null) {
        args.remove("-p-");
        args.insert(1, "-p$password");
      }
      // Skip integrity test on Android (saves time, verified during extraction)
      if (password == null && !Platform.isAndroid) {
        try {
          await _runTool(
            exe,
            ["t", "-y", "-p-", "-sccUTF-8", filePath],
            onProgress: onProgress,
            timeout: 300,
          );
        } catch (_) {}
      }
      LoggerService().info(
        "extract command: exe=$exe args=${_redactToolArgs(args)}",
      );
      late _ToolRunResult run;
      try {
        run = await _runTool(
          exe,
          args,
          onProgress: onProgress,
          timeout: extractTimeout,
        );
      } on _ToolFailure catch (e) {
        // A 4 KB/16 KB page mismatch or an arm64 multithreading bug can corrupt
        // decompression. Retrying the same file single-threaded is cheap next
        // to re-downloading several GB.
        if (!Platform.isAndroid ||
            !_isArchiveIntegrityError(e.raw) ||
            password != null) {
          rethrow;
        }
        LoggerService().warn(
          "extract failed with integrity error; retrying single-threaded: "
          "${_firstLine(e.raw)}",
        );
        try {
          await Directory(extractTempDir).delete(recursive: true);
        } catch (_) {}
        await Directory(extractTempDir).create(recursive: true);
        final singleThreaded = [
          ...args.sublist(0, args.length - 2),
          "-mmt=1",
          "--",
          args.last,
        ];
        run = await _runTool(
          exe,
          singleThreaded,
          onProgress: onProgress,
          timeout: extractTimeout,
        );
      }
      final produced = await Directory(extractTempDir).list().isEmpty;
      if (produced) {
        throw Exception(
          run.warned
              ? "解压没有产生文件（7-Zip 退出码 ${run.exitCode}）：${_firstLine(run.output)}"
              : "解压没有产生任何文件，压缩包可能是空的",
        );
      }
      checkCancellation();
      final source = await archiveInstallSource(extractTempDir);
      await _publishInstall(() async {
        await outputTree.checkedPath(gameDir);
        checkCancellation();
        if (task != null && task.installRelative != null && await Directory(finalDir).exists()) {
          // A server-layout directory may also contain other installed versions or APKs.
          final backup = await Directory(outputTree.root).createTemp('.sena_backup_');
          var keepBackup = false;
          try {
            await copyTreeSafely(source, finalDir, backupDirectory: backup.path,
                isCancelled: () => _stopped(task), onCommitted: () => task.status = 'done');
          } on ArchiveRollbackException {
            keepBackup = true;
            rethrow;
          } finally {
            if (!keepBackup) {
              try { await backup.delete(recursive: true); } catch (_) {}
            }
          }
          return;
        }
        await replaceDirectorySafely(
          source,
          finalDir,
          isCancelled: () => task != null && _stopped(task),
          onCommitted: () { if (task != null) task.status = "done"; },
        );
      });
    } finally {
      // Clean up temp directory
      try {
        await Directory(extractTempDir).delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _copyMergeWithRollback(
    DownloadTask task,
    String from,
    String to,
    String backupDir,
  ) => copyTreeSafely(
    from,
    to,
    backupDirectory: backupDir,
    isCancelled: () => _stopped(task),
    onCommitted: () => task.status = "done",
  );

  List<String> _redactToolArgs(List<String> args) {
    return args
        .map((arg) => arg.startsWith("-p") && arg != "-p-" ? "-p***" : arg)
        .toList();
  }

  /// 7-Zip writes UTF-8; `String.fromCharCodes` turned Chinese paths into mojibake.
  String _decodeToolOutput(List<int> bytes) {
    if (bytes.isEmpty) return "";
    try {
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (_) {
      return String.fromCharCodes(bytes).trim();
    }
  }

  Future<_ToolRunResult> _runTool(
    String exe,
    List<String> args, {
    void Function(double)? onProgress,
    int timeout = 1800,
    String? injectionAppId,
    bool tolerateWarnings = true,
    bool completeListing = false,
  }) async {
    // Android: bypass noexec by using dynamic linker to load the ELF
    if (Platform.isAndroid) {
      args = [exe, ...args];
      exe = "/system/bin/linker64";
    }
    final proc = await Process.start(exe, args);
    _extractionProcess = proc;
    try {
      await proc.stdin.close();
    } catch (_) {}
    // Also track in patch injection state for cross-instance cancellation
    if (injectionAppId != null) {
      _patchInjections[injectionAppId]?.extractProcess = proc;
    }

    // 7z usually writes progress to stderr, but some builds use stdout.
    final stderrChunks = <int>[];
    final stdoutChunks = <int>[];
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    var listingOverflow = false;
    void handleOutput(List<int> d, List<int> chunks) {
      final limit = completeListing && identical(chunks, stdoutChunks)
          ? maxArchiveListingBytes : 8192;
      if (completeListing && identical(chunks, stdoutChunks) && chunks.length + d.length > limit) {
        listingOverflow = true;
        proc.kill();
      }
      if (chunks.length < limit) chunks.addAll(d.take(limit - chunks.length));
      if (onProgress != null) {
        final s = _decodeToolOutput(d);
        final m = RegExp(r'\s+(\d+)%').firstMatch(s);
        if (m != null) {
          onProgress(int.parse(m.group(1)!) / 100.0);
        }
      }
    }

    final stderrSub = proc.stderr.listen((d) {
      handleOutput(d, stderrChunks);
    }, onDone: stderrDone.complete, onError: (Object error, StackTrace stack) {
      stderrDone.completeError(error, stack);
    });
    final stdoutSub = proc.stdout.listen((d) {
      handleOutput(d, stdoutChunks);
    }, onDone: stdoutDone.complete, onError: (Object error, StackTrace stack) {
      stdoutDone.completeError(error, stack);
    });

    // Wait with timeout
    int exitCode = -1;
    try {
      await Future.wait([
        proc.exitCode,
        stdoutDone.future,
        stderrDone.future,
      ]).timeout(Duration(seconds: timeout));
      exitCode = await proc.exitCode;
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      await stdoutSub.cancel();
      await stderrSub.cancel();
      _extractionProcess = null;
      if (injectionAppId != null)
        _patchInjections[injectionAppId]?.extractProcess = null;
      throw Exception("超时（${timeout}s）");
    } catch (e) {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      await stdoutSub.cancel();
      await stderrSub.cancel();
      _extractionProcess = null;
      if (injectionAppId != null)
        _patchInjections[injectionAppId]?.extractProcess = null;
      throw Exception("$e");
    }

    await stdoutSub.cancel();
    await stderrSub.cancel();
    _extractionProcess = null;
    if (injectionAppId != null)
      _patchInjections[injectionAppId]?.extractProcess = null;

    if (listingOverflow) {
      throw const ArchiveSafetyException("压缩包目录信息超过安全限制，拒绝解压");
    }
    final err = [
      _decodeToolOutput(stderrChunks),
      _decodeToolOutput(stdoutChunks),
    ].where((s) => s.isNotEmpty).join("\n");
    if (exitCode != 0 && !(tolerateWarnings && _isWarningExit(exitCode, err))) {
      final rawErr = err.isNotEmpty ? err : "exit code $exitCode";
      LoggerService().warn(
        "extract tool failed: exit=$exitCode args=${_redactToolArgs(args)} "
        "output=${rawErr.length > 2000 ? rawErr.substring(0, 2000) : rawErr}",
      );
      throw _ToolFailure(exitCode, rawErr, _formatToolError(rawErr));
    }
    if (exitCode == 1) {
      LoggerService().info(
        "extract tool finished with warnings: exit=1 "
        "output=${err.length > 2000 ? err.substring(0, 2000) : err}",
      );
    }
    return _ToolRunResult(
      exitCode: exitCode,
      output: completeListing ? utf8.decode(stdoutChunks) : err,
    );
  }

  /// 7-Zip exit 1 means warnings (timestamps, permissions, extra data) while
  /// the archive still extracted. Only a genuine archive/tool error is fatal.
  bool _isWarningExit(int code, String output) {
    if (code != 1) return false;
    final lower = output.toLowerCase();
    const fatal = [
      "data error",
      "crc failed",
      "crc error",
      "headers error",
      "cannot open",
      "can not open",
      "unexpected end",
      "is not archive",
      "no space left",
      "cannot allocate",
      "out of memory",
      "access is denied",
      "cannot create",
    ];
    return !fatal.any(lower.contains);
  }

  // ── helpers ──

  /// Strip path traversal sequences from a filename, keeping only the basename.
  String _safeName(String name) =>
      downloadComponent(name.split(RegExp(r"[/\\]")).last);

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
        ? _safeName(t.fileName) : downloadComponent(t.gameName, fallback: '_game');
    final relative = t.installRelative ?? '${downloadComponent(t.companyName, fallback: '_unknown')}/$legacyLeaf';
    final parts = safeArchiveRelativePath(relative).split('/');
    await Directory(dir).create(recursive: true);
    final tree = await SafeFileTree.open(dir);
    final parent = parts.take(parts.length - 1).join('/');
    if (parent.isNotEmpty) await tree.ensureDirectory(parent);
    await tree.checkedPath(relative);
    return (parent.isEmpty ? tree.root : await tree.checkedPath(parent), parts.last);
  }

  bool _stopped(DownloadTask t) => t._cancelled || t.status == "paused";

  void _trackTaskClient(DownloadTask t, http.Client client) {
    t._clients.add(client);
    t._client = client;
  }

  void _untrackTaskClient(DownloadTask t, http.Client client) {
    t._clients.remove(client);
    if (identical(t._client, client)) {
      t._client = t._clients.isEmpty ? null : t._clients.last;
    }
  }

  void _closeTaskClients(DownloadTask t) {
    for (final client in List<http.Client>.from(t._clients)) {
      try {
        client.close();
      } catch (_) {}
    }
    t._clients.clear();
    try {
      t._client?.close();
    } catch (_) {}
    t._client = null;
    _killTaskDownloadProcess(t);
  }

  void _killTaskDownloadProcess(DownloadTask t) {
    try {
      t._downloadProcess?.kill();
    } catch (_) {}
    t._downloadProcess = null;
  }

  void _setStatus(DownloadTask t, String s) {
    t.status = s;
    _emit();
  }

  void _killExtractor() {
    _extractionProcess?.kill();
    _extractionProcess = null;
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

  /// Try to refresh the access token before starting a download,
  /// using the refresh_token from ApiClient and extracting the server
  /// base URL from the download URL itself.

  void _emit({bool save = true}) {
    _controller.add(List.unmodifiable(_tasks));
    if (save) _saveTasks();
    if (!_hasActiveDownloads()) _stopForegroundService();
  }
}

class _Aria2DownloadTarget {
  final String url;
  final int? totalBytes;

  _Aria2DownloadTarget({required this.url, required this.totalBytes});
}

class _Aria2AttemptResult {
  final bool success;
  final bool stopped;
  final bool retryWithLowerSplit;
  final bool processStarted;
  final int? statusCode;
  final int receivedBytes;
  final String summary;

  const _Aria2AttemptResult({
    required this.success,
    required this.stopped,
    required this.retryWithLowerSplit,
    required this.processStarted,
    this.statusCode,
    this.receivedBytes = 0,
    this.summary = "",
  });

  const _Aria2AttemptResult.succeeded()
      : success = true,
        stopped = false,
        retryWithLowerSplit = false,
        processStarted = true,
        statusCode = null,
        receivedBytes = 0,
        summary = "";

  const _Aria2AttemptResult.stopped()
      : success = false,
        stopped = true,
        retryWithLowerSplit = false,
        processStarted = true,
        statusCode = null,
        receivedBytes = 0,
        summary = "";

  const _Aria2AttemptResult.failed({
    required this.retryWithLowerSplit,
    required this.processStarted,
    this.statusCode,
    this.receivedBytes = 0,
    this.summary = "",
  })  : success = false,
        stopped = false;
}

class _ParallelDownloadState {
  final int totalBytes;
  final List<_ParallelDownloadPart> parts;

  _ParallelDownloadState({required this.totalBytes, required this.parts});
}

class _ParallelDownloadPart {
  final int index;
  final int start;
  final int end;
  final String path;

  _ParallelDownloadPart({
    required this.index,
    required this.start,
    required this.end,
    required this.path,
  });

  int get length => end - start + 1;
}

class _ParallelDownloadProbe {
  final int totalBytes;

  _ParallelDownloadProbe({required this.totalBytes});
}

class _ParallelDownloadUnsupported implements Exception {
  final String message;

  _ParallelDownloadUnsupported(this.message);

  @override
  String toString() => message;
}

// ── Patch injection state (used by downloadPatch + SteamService) ──
class _PatchInjection {
  final DownloadTask task;
  final String tempPath;
  Process? extractProcess;
  bool cancelled = false;
  bool paused = false;

  _PatchInjection({required this.task, required this.tempPath});
}
