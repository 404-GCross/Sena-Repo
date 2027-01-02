part of '../download_service.dart';

const _openListRangeSize = 8 * 1024 * 1024;

extension _OpenListTransfer on DownloadService {
  bool _useOpenListRanges(DownloadTask task, {required bool sparse}) {
    if (task.sourceType != 'openlist' || !task.supportsResume || task._sequential) return false;
    if (!sparse && task.totalBytes < _openListRangeSize) return false;
    return Platform.isAndroid ||
        task._useDart ||
        (!sparse && _transferBudget > 0 && task.maxConnections == 1);
  }

  Future<List<MissingRange>?> _ariaGaps(DownloadTask task, File file) async {
    final control = File('${file.path}.aria2');
    if (await FileSystemEntity.type(control.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
        await control.length() > maxAriaCheckpointBytes) {
      return null;
    }
    final bytes = await control.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    if (task._controlDigest != null && task._controlDigest != digest) return null;
    final gaps = aria2MissingRanges(
      bytes,
      total: task.totalBytes,
      fileLength: await file.length(),
      confirmedPrefix: task._filledThrough,
    );
    if (gaps == null ||
        (gaps.length == 1 && gaps.single.start == 0 && gaps.single.end == task.totalBytes)) {
      return null;
    }
    task._controlDigest = digest;
    return gaps;
  }

  Future<void> _attemptOpenList(DownloadTask task, File file, {required bool sparse}) async {
    if (!task.supportsResume || task._etag == null) throw StateError('无法确认下载文件版本');
    final total = task.totalBytes;
    final gaps = sparse ? await _ariaGaps(task, file) : [(start: task.receivedBytes, end: total)];
    if (_stopped(task)) return;
    if (gaps == null) {
      _logTaskEvent(
        'download.checkpoint_invalid',
        '无法核实 Aria2 分片记录',
        task,
        level: LogLevel.warning,
      );
      await _restartOrPause(task, file, '无法核实 Aria2 分片记录', useDart: true);
      if (!_stopped(task)) await _attemptOpenList(task, file, sparse: false);
      return;
    }

    task._useDart = true;
    task.engine = 'Dart 单连接';
    task.connections = task.maxConnections = 1;
    task.streamPrefix = !sparse;
    task.receivedBytes = total - gaps.fold<int>(0, (sum, gap) => sum + gap.end - gap.start);
    task._lastBytes = task.receivedBytes;
    task._lastSpeedTime = DateTime.now();
    task.progress = task.receivedBytes / total;
    if (sparse) {
      _logTaskEvent(
        'download.aria2_handoff',
        '已接管 Aria2 断点，按范围补齐缺失数据',
        task,
        fields: {'retained': task.receivedBytes, 'gaps': gaps.length},
      );
    } else {
      _logTaskEvent(
        'download.openlist_ranges',
        '使用单连接分段下载网盘文件',
        task,
        fields: {'offset': task.receivedBytes, 'range_size': _openListRangeSize},
      );
    }
    _emit();

    final client = http.Client();
    _trackTaskClient(task, client);
    try {
      for (final gap in gaps) {
        var start = gap.start;
        while (start < gap.end) {
          if (_stopped(task)) return;
          if (!_ownsSession(task)) return _pauseForLogin(task);
          final end = min(start + _openListRangeSize, gap.end);
          final response = await _sendDownloadRequest(task, client, task._targetUrl, {
            'Range': 'bytes=$start-${end - 1}',
          });
          if (_stopped(task)) return;
          if (response.statusCode == 200) {
            await response.stream.listen((_) {}).cancel();
            if (task.receivedBytes > 0 || sparse) {
              await _restartOrPause(task, file, '来源忽略了续传请求', useDart: true);
            }
            if (_stopped(task)) return;
            task._sequential = true;
            return _attempt(task, file);
          }
          if (response.statusCode != 206) {
            throw DownloadHttpException(
              response.statusCode,
              '网盘分段请求失败',
              retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
            );
          }
          if (response.headers['content-range'] != 'bytes $start-${end - 1}/$total' ||
              response.contentLength != null && response.contentLength != end - start) {
            throw DownloadHttpException(412, '网盘分段范围与文件不一致');
          }
          task.headersReceived = true;
          await _writeStream(task, response, file, start, end, fillGap: sparse);
          if (_stopped(task)) return;
          start = end;
          if (sparse) await _saveTasks();
        }
      }
      if (task.receivedBytes != total || await file.length() != total) {
        throw http.ClientException('网盘下载数据不完整');
      }
      if (sparse) {
        // Keep the original control file intact until all holes have been filled.
        task.streamPrefix = true;
        await _saveTasks();
        await _deleteAria2ControlFile(file);
        task._filledThrough = 0;
        task._controlDigest = null;
      }
    } finally {
      client.close();
      _untrackTaskClient(task, client);
      if (_stopped(task)) await _saveTasks();
    }
  }
}
