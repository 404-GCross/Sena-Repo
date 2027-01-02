part of '../download_service.dart';

extension _Transfer on DownloadService {
  Map<String, String> _downloadAuthHeaders(DownloadTask task) =>
      task.headersForUrl(task.serverBaseUrl ?? '');

  bool _ownsSession(DownloadTask task) =>
      task.authUserId != null &&
      tokenForServer(task.serverBaseUrl, userId: task.authUserId) != null;

  void _pauseForLogin(DownloadTask task) {
    if (_stopped(task)) return;
    task.downloadUrl = '';
    task.error = '请先登录原服务器和账号再继续下载';
    task.state = DownloadStatus.paused;
    _closeTaskClients(task);
    _logTaskEvent('download.session_required', task.error!, task);
    _emit();
  }

  String _checkedDownloadUrl(DownloadTask task, String value, {required bool refreshed}) {
    final url = resolveDownloadUrl(
      task.serverBaseUrl,
      value,
      gameId: task.gameId,
      versionId: task.versionId,
      patchLookupKey: task.patchLookupKey,
    );
    if (url == null || url != value) {
      _logTaskEvent(
        url == null ? 'download.link_rejected' : 'download.link_rebased',
        url == null ? '下载地址无效或与任务不符' : '签名下载路径已使用当前服务器入口',
        task,
        level: url == null ? LogLevel.warning : LogLevel.info,
        fields: {
          'version_id': task.versionId,
          'stage': refreshed ? 'refresh' : 'initial',
          'source': task.sourceType,
          'received': task.receivedBytes,
        },
      );
    }
    if (url == null) {
      task.downloadUrl = '';
      throw const ApiResponseException('服务器返回无效下载链接，请检查反向代理的 HTTPS 和端口配置');
    }
    return url;
  }

  Future<void> _refreshSignedDownloadLink(DownloadTask task) async {
    final origin = serverOrigin(task.serverBaseUrl);
    final key = task.patchLookupKey;
    if (origin == null || (key == null && (task.gameId <= 0 || task.versionId <= 0))) {
      throw DownloadHttpException(401, '下载链接已过期，无法刷新');
    }
    task.phase = '正在重新获取下载地址';
    task.refreshCount++;
    _emit(save: false);
    final client = http.Client();
    _trackTaskClient(task, client);
    try {
      final uri = Uri.parse(
        key == null
            ? '$origin/api/download/${task.gameId}/${task.versionId}/link'
            : '$origin/api/steam/patches/${Uri.encodeComponent(key)}/link',
      );
      final req = http.Request('POST', uri)..followRedirects = false;
      req.headers.addAll(_downloadAuthHeaders(task));
      final response = await http
          .sendLogged(client, req, label: 'download.refresh')
          .timeout(_downloadConnectTimeout);
      if (response.statusCode != 200) {
        throw DownloadHttpException(
          response.statusCode,
          '刷新下载链接失败',
          retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
        );
      }
      final payload = tryDecodeJsonMap(
        await response.stream.bytesToString().timeout(_downloadConnectTimeout),
      );
      if (_stopped(task)) return;
      if (!_ownsSession(task)) return _pauseForLogin(task);
      final raw = payload?['url'];
      final url = _checkedDownloadUrl(task, raw is String ? raw : '', refreshed: true);
      final digest = payload?['sha256']?.toString().toLowerCase();
      if (digest != null && digest.isNotEmpty) {
        if (task.expectedSha256 != null && task.expectedSha256 != digest) {
          throw Exception('远端文件校验值已变化，请重新选择版本');
        }
        task.expectedSha256 = digest;
      }
      task.downloadUrl = url;
      task.expiresAt = int.tryParse('${payload?['expires_at']}') ?? 0;
      _logTaskEvent('download.refreshed', '已获取新下载地址', task, fields: {'count': task.refreshCount});
    } finally {
      client.close();
      _untrackTaskClient(task, client);
    }
  }

  int? _retryAfterSeconds(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) return max(0, seconds);
    try {
      return max(
        0,
        (HttpDate.parse(value).difference(DateTime.now()).inMilliseconds / 1000).ceil(),
      );
    } on Exception {
      return null;
    }
  }

  Future<void> _waitForRetry(DownloadTask task, String reason, int seconds) async {
    task.retryCount++;
    task.speedBytesPerSecond = 0;
    task.phase = reason;
    task._retryAt = DateTime.now().add(Duration(seconds: seconds));
    _logTaskEvent(
      'download.retry',
      reason,
      task,
      level: LogLevel.warning,
      fields: {
        'retry': task.retryCount,
        'delay': seconds,
        'engine': task.engine,
        'received': task.receivedBytes,
      },
    );
    _setStatus(task, DownloadStatus.retrying);
    while (!_stopped(task) && DateTime.now().isBefore(task._retryAt!)) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    task._retryAt = null;
    if (!_stopped(task)) _setStatus(task, DownloadStatus.downloading);
  }

  void _tickTransfer(DownloadTask task) {
    if (_stopped(task)) return;
    if (!_ownsSession(task)) {
      _pauseForLogin(task);
      return;
    }
    if (task._awaitingChoice) return;
    if (task.idleSeconds >= 10) {
      task.speedBytesPerSecond = 0;
      if (!task._stalled) {
        task._stalled = true;
        _logTaskEvent('download.stalled', '等待下载数据', task, level: LogLevel.warning);
      }
    } else if (task._stalled && task._lastData != null && !task._bandwidth.waiting) {
      task._stalled = false;
      _logTaskEvent('download.recovered', '下载传输已恢复', task);
    }
    if (task.activity != null) _emit(save: false);
    final now = DateTime.now();
    if (now.difference(task._lastNotifyTime).inSeconds >= 5) {
      task._lastNotifyTime = now;
      NotificationService().showDownloadProgress(
        id: task.notificationId,
        gameName: task.gameName,
        progress: task.progress,
        receivedBytes: task.checkedBytes ?? task.receivedBytes,
        totalBytes: task.totalBytes,
        status: task.activity,
        speed: task.speedBytesPerSecond,
      );
    }
  }

  Future<void> _download(DownloadTask t, File dest) async {
    await downloadSpeedLimitKbps;
    final timer = Timer.periodic(const Duration(seconds: 1), (_) => _tickTransfer(t));
    t.digestVerified = false;
    t.checkedBytes = null;
    var retries = 0;
    var rebalance = false;
    _DownloadProbe? retryProbe;
    var retryProgress = 0;
    var refreshes = 0;
    var lastRefreshProgress = -1;
    var renew =
        t.downloadUrl.isEmpty ||
        (t.expiresAt > 0 && t.expiresAt <= DateTime.now().millisecondsSinceEpoch ~/ 1000 + 30);
    try {
      if (!renew) t.downloadUrl = _checkedDownloadUrl(t, t.downloadUrl, refreshed: false);
      while (!_stopped(t)) {
        if (!_ownsSession(t)) return _pauseForLogin(t);
        var bounded = false;
        var startedAria = false;
        t.headersReceived = false;
        t.speedBytesPerSecond = 0;
        t.connections = null;
        try {
          if (renew) {
            await _refreshSignedDownloadLink(t);
            renew = false;
          }
          if (_stopped(t)) return;
          final resume = await _prepareTransfer(t, dest, previous: retryProbe);
          retryProbe = null;
          if (resume == null || _stopped(t)) return;
          if (!(t.streamPrefix && t.totalBytes > 0 && t.receivedBytes == t.totalBytes)) {
            _transfers.add(t);
            t._clock.start();
            t._lastData = DateTime.now();
            try {
              bounded = !resume.parallel && _useOpenListRanges(t, sparse: resume.aria);
              startedAria =
                  !bounded &&
                  (resume.aria ||
                      (!t._useDart &&
                          !t.streamPrefix &&
                          !t._sequential &&
                          t.supportsResume &&
                          _transferBudget == 0 &&
                          _canUseAria2Download(t)));
              if (bounded) {
                if (retries == 0) retryProgress = t._transferred;
                await _attemptOpenList(t, dest, sparse: resume.aria);
              } else if (startedAria && await _attemptAria2(t, dest, resume: resume.aria)) {
                if (_stopped(t)) return;
              } else if (!_stopped(t)) {
                t._useDart = true;
                if (!t.streamPrefix &&
                    t.supportsResume &&
                    !t._sequential &&
                    (t.maxConnections > 1 || resume.parallel)) {
                  await _attemptParallel(t, dest);
                } else {
                  await _attempt(t, dest);
                }
              }
            } on _BandwidthChanged {
              rebalance = true;
              rethrow;
            } finally {
              t._clock.stop();
              if (!rebalance) _transfers.remove(t);
              t._lastData = null;
              t.connections = null;
            }
          }
          if (_stopped(t)) return;
          if (!_ownsSession(t)) return _pauseForLogin(t);
          t.streamPrefix = true;
          await _verifyDownload(t, dest);
          if (!_ownsSession(t)) _pauseForLogin(t);
          return;
        } on _BandwidthChanged {
          rebalance = false;
          _logTaskEvent('download.rebalance', '正在重新分配下载带宽', t);
          continue;
        } catch (error) {
          _transfers.remove(t);
          if (_stopped(t)) return;
          final httpError = error is DownloadHttpException ? error : null;
          final code = httpError?.statusCode;
          retryProbe = null;
          if (startedAria &&
              t.sourceType == 'openlist' &&
              t.engine == 'Aria2' &&
              !t._pendingAriaCheck) {
            t._useDart = true;
          }
          if (code == 401 || code == 403) {
            if (renew && code == 401) return _pauseForLogin(t);
            final progressStep = bounded ? _openListRangeSize : 1;
            if (refreshes > 0 && t.receivedBytes - lastRefreshProgress >= progressStep) {
              refreshes = 0;
            }
            if (renew || refreshes >= 2) throw Exception('下载授权失效或无权访问该资源（HTTP $code）');
            _logTaskEvent(
              'download.refresh_required',
              '文件请求被拒绝，正在刷新下载地址',
              t,
              level: LogLevel.warning,
              fields: {
                'status': code,
                'engine': t.engine,
                'received': t.receivedBytes,
                'source': t.sourceType,
              },
            );
            if (t.sourceType == 'openlist' && code == 403 && t.maxConnections > 1) {
              _reduceConnections(t, 'OpenList 分段请求被拒绝');
            }
            if (refreshes == 0) lastRefreshProgress = t.receivedBytes;
            refreshes++;
            renew = true;
            continue;
          }
          if (code == 404) throw Exception('下载文件不存在，请检查资源（HTTP 404）');
          if (error is FileSystemException && const {28, 112}.contains(error.osError?.errorCode)) {
            t.error = '磁盘空间不足，释放空间后可继续';
            t.state = DownloadStatus.paused;
            _emit();
            return;
          }
          if (error is! SocketException &&
              error is! http.ClientException &&
              error is! TimeoutException &&
              !const {408, 412, 416, 429, 500, 502, 503, 504}.contains(code)) {
            rethrow;
          }
          final reason = code == null
              ? (error is TimeoutException ? '连接超时' : '网络连接中断')
              : '${httpError!.message}（HTTP $code）';
          if (code == 429 || code == 503 || code == null) _reduceConnections(t, reason);
          if (bounded && code == null && t._transferred - retryProgress >= _openListRangeSize) {
            retries = 0;
          }
          if (startedAria &&
              t.engine == 'Aria2' &&
              !t._useDart &&
              retries == _maxRetries - 1 &&
              (!await dest.exists() || await dest.length() == 0)) {
            t._useDart = true;
            _logTaskEvent('download.fallback', 'Aria2 未收到文件，切换 Dart 重试', t);
          }
          if (retries >= _maxRetries) {
            if (startedAria &&
                t.engine == 'Aria2' &&
                !t._useDart &&
                !t._pendingAriaCheck &&
                await dest.exists() &&
                await dest.length() > 0) {
              await _restartOrPause(t, dest, '$reason，Aria2 无法继续，切换备用引擎需要重新下载', useDart: true);
              if (!_stopped(t)) {
                retries = 0;
                continue;
              }
              return;
            }
            throw Exception('$reason，重试 $_maxRetries 次后仍失败');
          }
          final wait = httpError?.retryAfterSeconds ?? _retryDelays[retries];
          if (wait > 3600) throw Exception('$reason，请在 $wait 秒后重试');
          // A bounded read checks If-Match, the final origin and Content-Range on each request.
          if (bounded && !t._sequential && code == null && retries == 0) retryProbe = t._probe;
          retries++;
          await _waitForRetry(t, reason, wait);
        }
      }
    } finally {
      _transfers.remove(t);
      timer.cancel();
      t.phase = null;
      t.checkedBytes = null;
      t.speedBytesPerSecond = 0;
      if (_stopped(t) || t.patchLookupKey != null) NotificationService().cancel(t.notificationId);
    }
  }
}
