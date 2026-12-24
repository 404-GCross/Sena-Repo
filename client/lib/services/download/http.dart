part of '../download_service.dart';

class DownloadHttpException implements Exception {
  final int statusCode;
  final String message;
  final int? retryAfterSeconds;

  DownloadHttpException(this.statusCode, this.message, {this.retryAfterSeconds});

  @override
  String toString() => message;
}

extension _HttpTransfer on DownloadService {
  Future<void> _attempt(DownloadTask t, File dest) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    IOSink? sink;
    final writeBuffer = BytesBuilder(copy: false);
    try {
      final headers = <String, String>{"User-Agent": _downloadUserAgentForTask(t)};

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
          resp.statusCode == 206 &&
              !_validStreamRange(resp.headers['content-range'], t.receivedBytes, t.totalBytes)) {
        t.entityFingerprint = null;
        throw DownloadHttpException(412, '远端文件已变更，重新下载');
      }

      // Server doesn't support Range → reset
      if (t.receivedBytes > 0 && resp.statusCode != 206) {
        t.receivedBytes = 0;
        t.totalBytes = 0;
      }

      // Track total size
      final int cl = resp.contentLength ?? 0;
      final int total = t.receivedBytes + cl;
      if (total > 0) t.totalBytes = total;

      // Stream to file
      int received = t.receivedBytes;
      final downloadStartedAt = DateTime.now();
      final speedLimitEnabled = await downloadSpeedLimitKbps > 0;
      var lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
      var lastStateSave = DateTime.now();
      final uiEmitIntervalMs = Platform.isAndroid ? 500 : 250;
      final stateSaveIntervalMs = Platform.isAndroid ? 5000 : 2000;
      const notificationIntervalMs = 5000;
      const writeBufferThreshold = 1024 * 1024;
      void flushWriteBuffer() {
        if (writeBuffer.length == 0) return;
        sink?.add(writeBuffer.takeBytes());
      }

      sink = dest.openWrite(mode: t.receivedBytes > 0 ? FileMode.append : FileMode.write);
      t.streamPrefix = true;

      await for (final List<int> chunk in resp.stream.timeout(
        _downloadIdleTimeout,
        onTimeout: (sink) {
          sink.addError(TimeoutException("下载连接长时间没有收到数据", _downloadIdleTimeout));
        },
      )) {
        if (_stopped(t)) break;
        if (speedLimitEnabled) {
          await _throttleDownload(chunk.length);
        }
        writeBuffer.add(chunk);
        if (writeBuffer.length >= writeBufferThreshold) {
          flushWriteBuffer();
        }
        received += chunk.length;
        t.receivedBytes = received;
        // Calculate speed every ~1 second
        final now = DateTime.now();
        final elapsed = now.difference(t._lastSpeedTime).inMilliseconds;
        if (elapsed >= 1000) {
          t.speedBytesPerSecond = ((received - t._lastBytes) / elapsed * 1000).round();
          t._lastBytes = received;
          t._lastSpeedTime = now;
        }
        t.progress = t.totalBytes > 0 ? received / t.totalBytes : 0.0;
        if (now.difference(lastUiEmit).inMilliseconds >= uiEmitIntervalMs) {
          lastUiEmit = now;
          _emit(save: false);
        }
        if (now.difference(lastStateSave).inMilliseconds >= stateSaveIntervalMs) {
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
      }
      // Tell UI we're done downloading before slow disk flush
      flushWriteBuffer();
      if (_stopped(t)) return;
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
        if (writeBuffer.isNotEmpty && !t._cancelled) sink?.add(writeBuffer.takeBytes());
        await sink?.flush();
      } catch (_) {}
      try {
        await sink?.close();
      } catch (_) {}
      // Small delay for Android filesystem to update metadata
      if (Platform.isAndroid) await Future.delayed(const Duration(milliseconds: 200));
      client.close();
      _untrackTaskClient(t, client);
      // Sync counter with actual file size (critical for resume)
      try {
        final actualSize = await dest.length();
        if (actualSize > 0) t.receivedBytes = actualSize;
        if (t.totalBytes > 0 && actualSize >= t.totalBytes) t.receivedBytes = t.totalBytes;
      } catch (_) {}
      // Save task state immediately so resume has correct receivedBytes
      if (t.state == DownloadStatus.paused) _saveTasks();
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
    final logger = LoggerService();
    final origin = logger.effectiveContext;
    final hops = <String>[];
    final timer = Stopwatch()..start();
    void logResponse(LogLevel level, String message, {Object? error}) {
      logger.record(
        level,
        'download.response',
        '$method $message',
        module: 'download',
        origin: origin,
        taskId: task.taskId,
        error: error,
        fields: {'hops': hops, 'duration_ms': timer.elapsedMilliseconds},
      );
    }

    try {
      for (var redirectCount = 0; redirectCount < 8; redirectCount++) {
        final req = http.Request(method, current)..followRedirects = false;
        req.headers.addAll(baseHeaders);
        if (task._etag != null) req.headers['If-Match'] = task._etag!;
        req.headers.removeWhere((key, _) => key.toLowerCase() == "authorization");
        req.headers.addAll(task.headersForUrl(current.toString()));
        req.headers.putIfAbsent("User-Agent", () => _downloadUserAgent);
        req.headers.putIfAbsent("Accept", () => "*/*");

        final resp = await client
            .send(req)
            .timeout(
              _downloadConnectTimeout,
              onTimeout: () => throw TimeoutException(
                '连接下载地址超时: ${_downloadLogTarget(current)}',
                _downloadConnectTimeout,
              ),
            );
        hops.add('${_downloadLogTarget(current)} HTTP ${resp.statusCode}');
        if (resp.statusCode >= 300 && resp.statusCode < 400) {
          final location = resp.headers['location'];
          await resp.stream.drain<void>();
          if (location == null || location.trim().isEmpty) {
            throw Exception('下载重定向缺少 Location: HTTP ${resp.statusCode}');
          }
          final next = current.resolve(location.trim());
          if (serverOrigin(next.toString()) == null ||
              (current.scheme == 'https' && next.scheme != 'https')) {
            throw DownloadHttpException(502, '拒绝不安全的下载重定向');
          }
          current = next;
          continue;
        }
        if (task._etag != null && (resp.statusCode == 200 || resp.statusCode == 206)) {
          final size = resp.statusCode == 206
              ? _parseContentRangeTotal(resp.headers['content-range'])
              : resp.contentLength;
          if (downloadEntityFingerprint(current, resp.headers['etag'], size) !=
              task.entityFingerprint) {
            task.entityFingerprint = null;
            throw DownloadHttpException(412, '远端文件已变更，重新下载');
          }
        }
        onFinalUri?.call(current);
        logResponse(
          resp.statusCode >= 400 ? LogLevel.warning : LogLevel.debug,
          'HTTP ${resp.statusCode}',
        );
        return resp;
      }
      throw Exception('下载重定向次数过多');
    } catch (error) {
      logResponse(LogLevel.warning, '下载请求未完成：${_downloadLogTarget(current)}', error: error);
      rethrow;
    }
  }

  String _downloadLogTarget(Uri uri) {
    final port = uri.hasPort ? ":${uri.port}" : "";
    return "${uri.scheme}://${uri.host}$port";
  }
}
