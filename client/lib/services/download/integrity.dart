part of '../download_service.dart';

extension _Integrity on DownloadService {
  Future<void> _verifyDownload(DownloadTask task, File file) async {
    final size = await file.length();
    if (size == 0 ||
        task.totalBytes > 0 && size != task.totalBytes ||
        task.totalBytes <= 0 && task.expectedBytes > 0 && task.expectedBytes != size) {
      throw Exception(
        '下载文件大小不符：收到 $size 字节，预期 ${task.totalBytes > 0 ? task.totalBytes : task.expectedBytes} 字节',
      );
    }
    task.totalBytes = task.receivedBytes = size;
    final reader = await file.open();
    try {
      final prefix = utf8
          .decode(await reader.read(512), allowMalformed: true)
          .trimLeft()
          .toLowerCase();
      if (prefix.startsWith('<!doctype html') ||
          prefix.startsWith('<html') ||
          prefix.startsWith('<head>')) {
        task.streamPrefix = false;
        throw Exception('内容校验失败：下载来源返回了网页');
      }
    } finally {
      await reader.close();
    }
    final wanted = task.expectedSha256?.toLowerCase();
    if (wanted != null && wanted.isNotEmpty && !_stopped(task)) {
      task.phase = '正在校验 SHA-256';
      task.checkedBytes = 0;
      task.progress = 0;
      task.speedBytesPerSecond = 0;
      _emit();
      final watch = Stopwatch()..start();
      var last = 0;
      final stream = file.openRead().map((chunk) {
        if (_stopped(task)) throw StateError('校验已停止');
        final checked = task.checkedBytes! + chunk.length;
        task.checkedBytes = checked;
        final ms = watch.elapsedMilliseconds;
        if (ms - last >= 250 || checked == size) {
          task.speedBytesPerSecond = checked * 1000 ~/ max(1, ms);
          task.progress = checked / size;
          last = ms;
          _emit(save: false);
        }
        return chunk;
      });
      final digest = (await sha256.bind(stream).first).toString();
      if (digest != wanted) {
        task.streamPrefix = false;
        _logTaskEvent('download.invalid_hash', 'SHA-256 未通过，已停止安装', task, level: LogLevel.error);
        throw Exception('内容校验失败：SHA-256 不一致，已停止安装');
      }
      task.digestVerified = true;
    }
    task.progress = 1;
    _logTaskEvent(
      'download.verified',
      '下载文件检查通过',
      task,
      fields: {
        'bytes': size,
        'sha256_verified': task.digestVerified,
        'etag': task._etag != null,
        'engine': task.engine,
        'elapsed_ms': task.elapsed.inMilliseconds,
      },
    );
  }
}
