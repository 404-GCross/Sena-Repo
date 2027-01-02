part of '../download_service.dart';

enum DownloadStatus {
  pending,
  downloading,
  retrying,
  extracting,
  done,
  failed,
  paused,
  cancelled;

  bool get transferring => this == downloading || this == retrying;
  bool get unfinished => active || this == paused;

  bool get active => switch (this) {
    pending || downloading || retrying || extracting => true,
    done || failed || paused || cancelled => false,
  };
}

class DownloadTask {
  final String taskId;
  String? entityFingerprint;
  String? _etag;
  String? expectedSha256;
  _DownloadProbe? _probe;
  String get _targetUrl => _probe?.uri.toString() ?? downloadUrl;
  bool get supportsResume => _probe?.resumable ?? false;
  String get protocol => _probe?.uri.scheme.toUpperCase() ?? '未知';
  String engine = '';
  String? phase;
  int retryCount = 0;
  int refreshCount = 0;
  int? connections;
  int maxConnections = 1;
  bool digestVerified = false;
  int? checkedBytes;
  bool _awaitingChoice = false;
  bool _stalled = false;
  bool _useDart = false;
  bool _sequential = false;
  bool _pendingAriaCheck = false;
  int _filledThrough = 0;
  String? _controlDigest;
  DateTime? _lastData;
  DateTime? _retryAt;
  final _clock = Stopwatch();
  int _transferred = 0;
  final _bandwidth = _Bandwidth();
  int get notificationId => taskId.hashCode & 0x3fffffff;
  Duration get elapsed => _clock.elapsed;
  int get averageSpeed =>
      elapsed.inMilliseconds == 0 ? 0 : (_transferred * 1000 ~/ elapsed.inMilliseconds);
  int get idleSeconds =>
      _lastData == null || _bandwidth.waiting ? 0 : DateTime.now().difference(_lastData!).inSeconds;
  String? get activity {
    if (!state.transferring) return null;
    if (_retryAt != null) {
      return '$phase · ${max(0, _retryAt!.difference(DateTime.now()).inSeconds + 1)} 秒后重试';
    }
    if (phase != null) return phase;
    if (idleSeconds >= 10) {
      return '已 $idleSeconds 秒未收到数据，${max(0, _downloadIdleTimeout.inSeconds - idleSeconds)} 秒后尝试重连';
    }
    return null;
  }

  String? get eta {
    final remaining = totalBytes - (checkedBytes ?? receivedBytes);
    if (speedBytesPerSecond <= 0 ||
        remaining <= 0 ||
        state != DownloadStatus.downloading ||
        idleSeconds >= 10) {
      return null;
    }
    return downloadDuration(Duration(seconds: (remaining / speedBytesPerSecond).ceil()));
  }

  bool streamPrefix = false;
  bool _resumeRequested = false;
  static String newTaskId() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  factory DownloadTask.fromSaved(Map<String, dynamic> data, Set<String> seen) {
    final id = data['taskId'];
    final ownsPartial = id is String && RegExp(r'^[0-9a-f]{32}$').hasMatch(id) && seen.add(id);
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
      expectedSha256: data['expectedSha256'] as String?,
      status: data['status'] ?? 'failed',
      outputPath: data['outputPath'],
      installRelative: data['installRelative'] == null
          ? null
          : safeArchiveRelativePath(data['installRelative']),
    );
    if (ownsPartial) {
      task.receivedBytes = data['receivedBytes'] ?? 0;
      task.totalBytes = data['totalBytes'] ?? 0;
      task.progress = (data['progress'] ?? 0).toDouble();
      task.entityFingerprint = data['entityFingerprint'];
      task.streamPrefix = data['streamPrefix'] == true;
      task.needsPassword = data['needsPassword'] == true;
      task._pendingAriaCheck = data['pendingAriaCheck'] == true;
      if (data['filledThrough'] is int && data['controlDigest'] is String) {
        task._filledThrough = data['filledThrough'];
        task._controlDigest = data['controlDigest'];
      }
      task._useDart = data['useDart'] == true;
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

  DownloadStatus state;
  String get status => state.name;
  final processes = TaskProcesses();
  double progress;
  int receivedBytes;
  int totalBytes;
  int speedBytesPerSecond = 0;
  String? error;
  String? outputPath;
  final DateTime startedAt;
  bool get _cancelled => state == DownloadStatus.cancelled;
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
    this.expectedSha256,
    String status = "pending",
    this.progress = 0,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.error,
    this.outputPath,
  }) : taskId = taskId ?? newTaskId(),
       state = DownloadStatus.values.firstWhere(
         (s) => s.name == status,
         orElse: () => DownloadStatus.failed,
       ),
       startedAt = DateTime.now();

  String get fileKey => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            serverOrigin(serverBaseUrl),
            authUserId,
            gameId,
            versionId,
            patchLookupKey,
            taskId,
          ]),
        ),
      )
      .toString();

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
    'expectedSha256': expectedSha256,
    'pendingAriaCheck': _pendingAriaCheck,
    if (_controlDigest != null) ...{
      'controlDigest': _controlDigest,
      'filledThrough': _filledThrough,
    },
    'useDart': _useDart,
    "status": status,
    "progress": progress,
    "receivedBytes": receivedBytes,
    "totalBytes": totalBytes,
    "needsPassword": needsPassword,
    "outputPath": outputPath,
    "startedAt": startedAt.toIso8601String(),
  };
}

String downloadDuration(Duration duration) {
  final h = duration.inHours;
  final m = duration.inMinutes % 60;
  final s = duration.inSeconds % 60;
  return '${h > 0 ? '$h 小时 ' : ''}${m > 0 ? '$m 分 ' : ''}$s 秒';
}
