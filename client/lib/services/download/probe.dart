part of '../download_service.dart';

class _DownloadProbe {
  final Uri uri;
  final int size;
  final String? tag;
  final String? fingerprint;
  final bool ranged;
  final bool supportsHead;

  _DownloadProbe(this.uri, this.size, this.tag, this.ranged, this.supportsHead)
    : fingerprint = downloadEntityFingerprint(uri, tag, size);

  bool get resumable => ranged && fingerprint != null;
}

extension _Probing on DownloadService {
  Future<_DownloadProbe> _probeTarget(DownloadTask task) async {
    final client = http.Client();
    _trackTaskClient(task, client);
    Uri? resolved;
    try {
      final response = await _sendDownloadRequest(task, client, task.downloadUrl, const {
        'Range': 'bytes=0-0',
      }, onFinalUri: (uri) => resolved = uri);
      try {
        final ranged = response.statusCode == 206;
        if (!ranged && response.statusCode != 200) {
          throw DownloadHttpException(
            response.statusCode,
            '无法确认远端文件',
            retryAfterSeconds: _retryAfterSeconds(response.headers['retry-after']),
          );
        }
        final range = response.headers['content-range'];
        final size = ranged ? _parseContentRangeTotal(range) : response.contentLength;
        if (ranged &&
            (size == null ||
                size <= 0 ||
                range != 'bytes 0-0/$size' ||
                (response.contentLength != null && response.contentLength != 1))) {
          throw DownloadHttpException(502, '来源返回的探测范围无效');
        }
        return _DownloadProbe(
          resolved!,
          size ?? 0,
          response.headers['etag'],
          ranged,
          response.headers['x-sena-download-head'] == '1',
        );
      } finally {
        await response.stream.listen((_) {}).cancel();
      }
    } finally {
      client.close();
      _untrackTaskClient(task, client);
    }
  }

  int _connectionLimit(DownloadTask task) {
    final size = task.totalBytes;
    if (!task.supportsResume || size < _parallelDownloadMinSize || task._sequential) return 1;
    final cloud = task.sourceType == 'openlist';
    final initial = size < 128 * 1024 * 1024
        ? (cloud ? 1 : 2)
        : size < 512 * 1024 * 1024
        ? (cloud ? 2 : 4)
        : (cloud ? 4 : 8);
    final now = DateTime.now();
    _sourceLimits.removeWhere((_, limit) => limit.$2.isBefore(now));
    return min(initial, _sourceLimits[task._probe!.uri.origin]?.$1 ?? initial);
  }

  void _reduceConnections(DownloadTask task, String reason) {
    final origin = task._probe?.uri.origin;
    if (origin == null || task.maxConnections <= 1) return;
    final next = max(1, task.maxConnections ~/ 2);
    _sourceLimits[origin] = (next, DateTime.now().add(const Duration(minutes: 5)));
    _logTaskEvent(
      'download.reduce_connections',
      '下载连接数已调低',
      task,
      fields: {'from': task.maxConnections, 'to': next, 'reason': reason},
    );
    task.maxConnections = next;
  }

  Future<({bool aria, bool parallel})?> _prepareTransfer(
    DownloadTask task,
    File dest, {
    _DownloadProbe? previous,
  }) async {
    task._etag = null;
    task.phase = previous == null ? '正在核对下载来源' : null;
    final probe = previous ?? await _probeTarget(task);
    if (_stopped(task)) return null;
    task._probe = probe;
    final same = probe.resumable && task.entityFingerprint == probe.fingerprint;
    final length = await dest.exists() ? await dest.length() : 0;
    final control = await File('${dest.path}.aria2').exists();
    final parts = await _readParallelDownloadState(dest);
    final parallel = same && !control && parts != null && parts.totalBytes == probe.size;
    final prefix = same && !control && task.streamPrefix && length > 0 && length <= probe.size;
    final completed = same && task._pendingAriaCheck && !control && length == probe.size;
    final aria = same && control && length > 0 && length <= probe.size;
    if (parallel) {
      task._useDart = true;
      task.receivedBytes = await _parallelDownloadedBytesForParts(parts.parts);
    } else if (prefix || completed) {
      task.receivedBytes = length;
    } else if (!aria) {
      if (length > 0 || parts != null || await _parallelDownloadStateFile(dest).exists()) {
        await _restartOrPause(task, dest, !same ? '文件版本已变化或来源不支持可靠续传' : '下载断点不完整');
        if (_stopped(task)) return null;
      } else {
        if (control) await _deleteAria2ControlFile(dest);
        task.receivedBytes = 0;
      }
    }
    task.streamPrefix = !parallel && (prefix || completed);
    task._pendingAriaCheck = false;
    task.totalBytes = probe.size;
    task.progress = probe.size > 0 ? (task.receivedBytes / probe.size).clamp(0.0, 1.0) : 0;
    task.entityFingerprint = probe.fingerprint;
    task._etag = probe.fingerprint != null ? probe.tag : null;
    task.maxConnections = _connectionLimit(task);
    task._lastBytes = task.receivedBytes;
    task._lastSpeedTime = DateTime.now();
    task.phase = null;
    _logTaskEvent(
      previous == null ? 'download.probed' : 'download.range_retry',
      previous == null ? '已核对下载来源' : '沿用已核实的文件标识重试分段',
      task,
      fields: {
        'range': probe.ranged,
        'resumable': probe.resumable,
        'limit': task.maxConnections,
        'resume': aria
            ? 'aria2'
            : parallel
            ? 'parts'
            : task.streamPrefix
            ? 'prefix'
            : 'none',
      },
    );
    await _saveTasks();
    return (aria: aria, parallel: parallel);
  }

  Future<void> _restartOrPause(
    DownloadTask task,
    File dest,
    String reason, {
    bool useDart = false,
  }) async {
    if (_stopped(task)) return;
    task._awaitingChoice = true;
    task.phase = '等待确认是否重新下载';
    task._lastData = null;
    task.speedBytesPerSecond = 0;
    _emit();
    bool restart = false;
    try {
      await (_dialogs = _dialogs
          .then((_) async {
            if (!_stopped(task)) restart = await confirmRestart?.call(task, reason) ?? false;
          })
          .catchError((Object e) {
            LoggerService().warn('下载确认不可用，已保留断点', e);
          }));
    } finally {
      task._awaitingChoice = false;
    }
    if (_stopped(task)) return;
    _logTaskEvent(
      'download.restart_choice',
      restart ? '已确认重新下载' : '已保留断点',
      task,
      fields: {'reason': reason, 'received': task.receivedBytes},
    );
    if (!restart) {
      task.error = '$reason，已保留断点';
      task.state = DownloadStatus.paused;
      _emit();
      return;
    }
    if (await dest.exists()) await dest.delete();
    await _deleteAria2ControlFile(dest);
    await _deleteParallelDownloadState(dest);
    task._useDart = useDart;
    task._pendingAriaCheck = false;
    task._filledThrough = 0;
    task._controlDigest = null;
    task.streamPrefix = false;
    task.receivedBytes = 0;
    task.progress = 0;
    task.phase = null;
    await _saveTasks();
  }
}
