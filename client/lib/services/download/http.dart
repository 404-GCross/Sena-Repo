part of '../download_service.dart';

class DownloadHttpException implements Exception {
  final int statusCode;
  final String message;
  final int? retryAfterSeconds;
  DownloadHttpException(this.statusCode, this.message, {this.retryAfterSeconds});
  @override
  String toString() => '$message（HTTP $statusCode）';
}

extension _HttpTransfer on DownloadService {
  int? _parseContentRangeTotal(String? value) {
    final match = RegExp(r'^bytes \d+-\d+/(\d+)$').firstMatch(value ?? '');
    return match == null ? null : int.tryParse(match[1]!);
  }

  Future<void> _attempt(DownloadTask t, File dest) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    t.engine = 'Dart 单连接';
    t.maxConnections = 1;
    t.connections = 1;
    try {
      final response = await _sendDownloadRequest(t, client, t._targetUrl, {
        if (t.receivedBytes > 0) 'Range': 'bytes=${t.receivedBytes}-',
      });
      t.headersReceived = true;
      if (response.statusCode == 206) {
        if (response.headers['content-range'] !=
            'bytes ${t.receivedBytes}-${t.totalBytes - 1}/${t.totalBytes}') {
          throw DownloadHttpException(412, '续传范围错误');
        }
      } else if (response.statusCode == 200) {
        if (t.receivedBytes > 0) {
          await _restartOrPause(t, dest, '来源忽略了续传请求', useDart: true);
          if (_stopped(t)) return;
        }
        t.totalBytes = response.contentLength ?? t.totalBytes;
      } else {
        throw DownloadHttpException(
          response.statusCode,
          '文件请求失败',
          retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
        );
      }
      if (_stopped(t)) return;
      t.streamPrefix = true;
      _emit();
      await _writeStream(t, response, dest, t.receivedBytes, t.totalBytes);
    } finally {
      client.close();
      _untrackTaskClient(t, client);
      if (t.streamPrefix && await dest.exists()) t.receivedBytes = await dest.length();
      if (_stopped(t)) await _saveTasks();
    }
  }

  Future<void> _writeStream(
    DownloadTask t,
    http.StreamedResponse response,
    File file,
    int offset,
    int length, {
    bool fillGap = false,
  }) async {
    final writer = await file.open(
      mode: offset == 0 && !fillGap ? FileMode.write : FileMode.append,
    );
    var received = offset;
    var lastSave = DateTime.now();
    var lastUi = DateTime.fromMillisecondsSinceEpoch(0);
    final buffer = BytesBuilder(copy: false);
    Future<void> flush() async {
      if (buffer.isEmpty) return;
      final bytes = buffer.takeBytes();
      await writer.writeFrom(bytes);
      if (fillGap) t._filledThrough += bytes.length;
    }

    try {
      final size = await writer.length();
      if (fillGap) {
        if (size < offset || size > t.totalBytes) throw Exception('本地下载文件已被修改');
        await writer.setPosition(offset);
        t._filledThrough = offset;
      } else if (size != offset) {
        throw Exception('本地下载文件已被修改');
      }
      await for (final chunk in response.stream.timeout(_downloadIdleTimeout)) {
        if (_stopped(t)) return;
        if (length > 0 && received + chunk.length > length) {
          throw DownloadHttpException(502, '下载数据超出预期长度');
        }
        t._lastData = DateTime.now();
        await _throttleDownload(t, chunk.length);
        if (_stopped(t)) return;
        buffer.add(chunk);
        if (buffer.length >= 1024 * 1024) await flush();
        received += chunk.length;
        t.receivedBytes += chunk.length;
        t._transferred += chunk.length;
        final now = DateTime.now();
        final ms = now.difference(t._lastSpeedTime).inMilliseconds;
        if (ms >= 1000) {
          t.speedBytesPerSecond = max(0, (t.receivedBytes - t._lastBytes) * 1000 ~/ ms);
          t._lastBytes = t.receivedBytes;
          t._lastSpeedTime = now;
        }
        t.progress = t.totalBytes > 0 ? t.receivedBytes / t.totalBytes : 0;
        if (now.difference(lastUi).inMilliseconds >= (Platform.isAndroid ? 500 : 250)) {
          lastUi = now;
          _emit(save: false);
        }
        if (now.difference(lastSave).inSeconds >= (Platform.isAndroid ? 5 : 2)) {
          lastSave = now;
          unawaited(_saveTasks());
        }
      }
      if (length > 0 && received != length) throw http.ClientException('连接提前关闭');
    } finally {
      try {
        await flush();
      } finally {
        await writer.close();
      }
    }
  }

  Future<http.StreamedResponse> _sendDownloadRequest(
    DownloadTask task,
    http.Client client,
    String url,
    Map<String, String> headers, {
    void Function(Uri uri)? onFinalUri,
  }) async {
    if (serverOrigin(url) == null) throw Exception('下载链接无效');
    var uri = Uri.parse(url);
    final hops = <String>[];
    final watch = Stopwatch()..start();
    var succeeded = false;
    try {
      for (var count = 0; count < 8; count++) {
        if (_stopped(task)) throw http.ClientException('下载已停止');
        final req = http.Request('GET', uri)..followRedirects = false;
        req.headers.addAll({
          'User-Agent': _downloadUserAgentForTask(task),
          'Accept-Encoding': 'identity',
          'Accept': '*/*',
          ...headers,
          if (task._etag != null) 'If-Match': task._etag!,
          ...task.headersForUrl(uri.toString()),
        });
        final response = await client.send(req).timeout(_downloadConnectTimeout);
        final status = response.statusCode;
        hops.add('${uri.origin} HTTP $status');
        if (status >= 300 && status < 400) {
          final location = response.headers['location'];
          await response.stream.listen((_) {}).cancel();
          if (location == null || location.trim().isEmpty) {
            throw DownloadHttpException(502, '重定向地址缺失');
          }
          final next = uri.resolve(location.trim());
          if (serverOrigin(next.toString()) == null ||
              (uri.scheme == 'https' && next.scheme != 'https')) {
            throw DownloadHttpException(502, '拒绝不安全的下载重定向');
          }
          uri = next;
          continue;
        }
        if (status == 200 || status == 206) {
          final mime = response.headers['content-type']?.toLowerCase() ?? '';
          if (mime.contains('text/html') || mime.contains('application/xhtml')) {
            throw DownloadHttpException(403, '下载地址返回了网页');
          }
          if ((response.headers['content-encoding'] ?? 'identity') != 'identity') {
            throw DownloadHttpException(502, '下载响应编码不支持分段校验');
          }
          final length = status == 206
              ? _parseContentRangeTotal(response.headers['content-range'])
              : response.contentLength;
          if (task._etag != null &&
              downloadEntityFingerprint(uri, response.headers['etag'], length) !=
                  task.entityFingerprint) {
            throw DownloadHttpException(412, '远端文件版本已变化');
          }
          succeeded = true;
        }
        onFinalUri?.call(uri);
        return response;
      }
      throw Exception('下载重定向次数过多');
    } finally {
      _logTaskEvent(
        'download.response',
        succeeded ? '收到下载响应' : '下载请求未完成',
        task,
        level: succeeded ? LogLevel.debug : LogLevel.warning,
        fields: {'hops': hops, 'duration_ms': watch.elapsedMilliseconds},
      );
    }
  }
}
