part of '../download_service.dart';

extension _Transfer on DownloadService {
  Future<void> _refreshSignedDownloadLink(DownloadTask task) async {
    final origin = serverOrigin(task.serverBaseUrl);
    final patchKey = task.patchLookupKey;
    if (origin == null || (patchKey == null && (task.gameId <= 0 || task.versionId <= 0))) {
      throw DownloadHttpException(401, "下载链接已过期，无法刷新");
    }
    final client = http.Client();
    try {
      final uri = Uri.parse(
        patchKey == null
            ? "$origin/api/download/${task.gameId}/${task.versionId}/link"
            : "$origin/api/steam/patches/${Uri.encodeComponent(patchKey)}/link",
      );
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

  int? _retryAfterSeconds(String? value) {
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
        _setStatus(t, DownloadStatus.retrying);
        final delay = e.retryAfterSeconds ?? _retryDelays[attempt];
        await Future.delayed(Duration(seconds: delay.clamp(1, 120).toInt()));
        if (_stopped(t)) return;
        _setStatus(t, DownloadStatus.downloading);
      } on http.ClientException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries) throw Exception("网络中断（重试$_maxRetries次后仍失败）: $e");
        _setStatus(t, DownloadStatus.retrying);
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, DownloadStatus.downloading);
      } on SocketException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries) throw Exception("网络不通（重试$_maxRetries次后仍失败）: $e");
        _setStatus(t, DownloadStatus.retrying);
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, DownloadStatus.downloading);
      } on TimeoutException catch (e) {
        if (_stopped(t)) return;
        if (attempt >= _maxRetries) {
          throw Exception("下载超时（重试$_maxRetries次后仍失败）: ${e.message ?? e}");
        }
        _setStatus(t, DownloadStatus.retrying);
        await Future.delayed(Duration(seconds: _retryDelays[attempt]));
        if (_stopped(t)) return;
        _setStatus(t, DownloadStatus.downloading);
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
      final response = await _sendDownloadRequest(task, client, task.downloadUrl, {
        'Range': 'bytes=0-0',
      }, onFinalUri: (uri) => resolved = uri);
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw DownloadHttpException(response.statusCode, '下载链接失效');
      }
      length = response.statusCode == 206
          ? _parseContentRangeTotal(response.headers['content-range'])
          : response.contentLength;
      final tag = response.headers['etag'];
      if (response.statusCode >= 400 && response.statusCode != 416) {
        throw DownloadHttpException(
          response.statusCode,
          '无法确认远端文件',
          retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
        );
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
    final streamResume =
        sameEntity && task.streamPrefix && !await control.exists() && size > 0 && size <= length!;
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
}
