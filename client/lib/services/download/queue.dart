part of '../download_service.dart';

extension _QueueStorage on DownloadService {
  Future<void> _restoreTasks() async {
    try {
      await ApiClient.restoreToken();
      final prefs = await SharedPreferences.getInstance();
      final data = prefs.getStringList("saved_tasks") ?? [];
      final seen = <String>{};
      for (final json in data) {
        try {
          final task = DownloadTask.fromSaved(jsonDecode(json), seen);
          if (task.authUserId == null ||
              tokenForServer(task.serverBaseUrl, userId: task.authUserId) == null) {
            task.state = DownloadStatus.paused;
            task.error = '请先登录原服务器和账号再继续下载';
          } else if (task.state.active) {
            task.state = DownloadStatus.pending;
          }
          _tasks.add(task);
        } catch (_) {
          LoggerService().warn('跳过无法解析的旧下载记录');
        }
      }
      if (data.isNotEmpty) await _writeTasks(prefs);
      for (final key in prefs.getKeys().where(
        (k) => RegExp(r'^resume_(?:total_)?\d+_\d+$').hasMatch(k),
      )) {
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
          .where((t) => t.state != DownloadStatus.done && t.state != DownloadStatus.cancelled)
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
}
