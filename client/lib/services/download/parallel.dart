part of '../download_service.dart';

class _ParallelDownloadPart {
  final int start;
  final int end;
  final File file;
  _ParallelDownloadPart(File dest, int index, this.start, this.end)
    : file = File('${dest.path}.part_$index');
  int get length => end - start + 1;

  Future<int> get received async {
    if (!await file.exists()) return 0;
    final size = await file.length();
    if (size > length) throw Exception('下载分片长度异常');
    return size;
  }
}

typedef _Parts = List<_ParallelDownloadPart>;

extension _ParallelEngine on DownloadService {
  File _parallelDownloadStateFile(File dest) => File('${dest.path}.parallel.json');

  Future<({int totalBytes, _Parts parts})?> _readParallelDownloadState(File dest) async {
    final file = _parallelDownloadStateFile(dest);
    if (!await file.exists()) return null;
    try {
      final data = jsonDecode(await file.readAsString()) as Map;
      final total = data['totalBytes'] as int;
      final rows = data['parts'] as List;
      if (data['version'] != 1 || rows.isEmpty || rows.length > _parallelDownloadMaxParts) {
        return null;
      }
      final parts = <_ParallelDownloadPart>[];
      var cursor = 0;
      for (final row in rows) {
        final part = _ParallelDownloadPart(dest, parts.length, row['start'], row['end']);
        if (row['index'] != parts.length ||
            row['path'] != part.file.path ||
            part.start != cursor ||
            part.end < cursor ||
            part.end >= total ||
            await part.file.exists() && await part.file.length() > part.length) {
          return null;
        }
        parts.add(part);
        cursor = part.end + 1;
      }
      if (cursor != total) return null;
      return (totalBytes: total, parts: parts);
    } catch (error) {
      LoggerService().warn('下载分片记录不可用：${error.runtimeType}');
      return null;
    }
  }

  Future<_Parts> _parallelDownloadParts(File dest, int total) async {
    final saved = await _readParallelDownloadState(dest);
    if (saved != null && saved.totalBytes == total) return saved.parts;
    final state = _parallelDownloadStateFile(dest);
    if (await state.exists()) throw Exception('分片记录已改变，请重新核对下载任务');
    final size = max(_parallelDownloadMinPartSize, (total / _parallelDownloadMaxParts).ceil());
    final parts = <_ParallelDownloadPart>[];
    for (var start = 0; start < total; start += size) {
      final part = _ParallelDownloadPart(dest, parts.length, start, min(total, start + size) - 1);
      if (await part.file.exists()) throw Exception('存在未核实的旧分片，不能直接复用');
      parts.add(part);
    }
    final tmp = File('${state.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'version': 1,
        'totalBytes': total,
        'parts': [
          for (final (i, p) in parts.indexed)
            {'index': i, 'start': p.start, 'end': p.end, 'path': p.file.path},
        ],
      }),
      flush: true,
    );
    await tmp.rename(state.path);
    return parts;
  }

  Future<int> _parallelDownloadedBytesForParts(_Parts parts) async {
    var received = 0;
    for (final part in parts) {
      received += await part.received;
    }
    return received;
  }

  Future<void> _deleteParallelDownloadState(File dest) async {
    final state = _parallelDownloadStateFile(dest);
    await _deleteFileQuietly(state.path);
    await _deleteFileQuietly('${state.path}.tmp');
    for (var i = 0; i < _parallelDownloadMaxParts; i++) {
      await _deleteFileQuietly('${dest.path}.part_$i');
    }
  }

  Future<void> _attemptParallel(DownloadTask t, File dest) async {
    final parts = await _parallelDownloadParts(dest, t.totalBytes);
    t.engine = 'Dart 分片';
    t.connections = 0;
    t.receivedBytes = await _parallelDownloadedBytesForParts(parts);
    t._lastBytes = t.receivedBytes;
    t.progress = t.receivedBytes / t.totalBytes;
    _emit();
    var index = 0;
    Object? failure;
    Future<void> worker() async {
      while (!_stopped(t) && failure == null && index < parts.length) {
        final part = parts[index++];
        try {
          final existing = await part.received;
          if (existing == part.length) continue;
          if (failure != null || _stopped(t)) return;
          await _downloadParallelPart(t, part, existing);
        } catch (error) {
          failure ??= error;
          _closeTaskClients(t);
        }
      }
    }

    await Future.wait(List.generate(min(parts.length, t.maxConnections), (_) => worker()));
    if (_stopped(t)) return;
    t.receivedBytes = await _parallelDownloadedBytesForParts(parts);
    if (failure != null) {
      if (failure is _RangeIgnored) {
        if (t.receivedBytes > 0) {
          await _restartOrPause(t, dest, '来源不再支持分片下载', useDart: true);
        } else {
          await _deleteParallelDownloadState(dest);
        }
        if (_stopped(t)) return;
        t._sequential = true;
        await _attempt(t, dest);
        return;
      }
      throw failure!;
    }
    if (t.receivedBytes != t.totalBytes) throw http.ClientException('下载分片不完整');
    t.phase = '正在合并下载分片';
    t._lastData = null;
    t.speedBytesPerSecond = 0;
    _emit();
    final sink = dest.openWrite();
    try {
      for (final part in parts) {
        if (_stopped(t)) return;
        await sink.addStream(part.file.openRead());
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (_stopped(t)) return;
    if (await dest.length() != t.totalBytes) throw Exception('分片合并后文件长度异常');
    t.streamPrefix = true;
    await _saveTasks();
    await _deleteParallelDownloadState(dest);
  }

  Future<void> _downloadParallelPart(
    DownloadTask t,
    _ParallelDownloadPart part,
    int existing,
  ) async {
    final client = http.Client();
    _trackTaskClient(t, client);
    final start = part.start + existing;
    t.connections = (t.connections ?? 0) + 1;
    try {
      final response = await _sendDownloadRequest(t, client, t._targetUrl, {
        'Range': 'bytes=$start-${part.end}',
      });
      if (response.statusCode == 200) throw _RangeIgnored();
      if (response.statusCode != 206) {
        throw DownloadHttpException(
          response.statusCode,
          '分片请求失败',
          retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
        );
      }
      if (response.headers['content-range'] != 'bytes $start-${part.end}/${t.totalBytes}' ||
          response.contentLength != null && response.contentLength != part.length - existing) {
        throw DownloadHttpException(412, '下载分片范围与文件不一致');
      }
      t.headersReceived = true;
      await _writeStream(t, response, part.file, existing, part.length);
    } finally {
      t.connections = (t.connections ?? 1) - 1;
      client.close();
      _untrackTaskClient(t, client);
    }
  }
}

class _RangeIgnored implements Exception {}
