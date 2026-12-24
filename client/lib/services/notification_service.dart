/// Android download progress notification via flutter_local_notifications.
library;

import "dart:io" show Platform;

import "package:flutter_local_notifications/flutter_local_notifications.dart";

class NotificationService {
  static final NotificationService _instance = NotificationService._();
  factory NotificationService() => _instance;
  NotificationService._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;
  bool _permissionChecked = false;
  bool _permissionGranted = true;
  final Set<int> _progressUpdatesInFlight = <int>{};

  Future<void> init() async {
    if (!Platform.isAndroid) return;
    if (_initialized) return;

    const androidSettings = AndroidInitializationSettings(
      "@mipmap/ic_launcher",
    );
    await _plugin.initialize(
      const InitializationSettings(android: androidSettings),
    );
    _initialized = true;
  }

  /// Request notification permission (Android 13+).
  /// Show rationale dialog first, then system permission dialog.
  Future<bool> requestPermission() async {
    if (!Platform.isAndroid) return true;
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return true;
    final granted = await android.requestNotificationsPermission();
    return granted ?? false;
  }

  Future<bool> ensurePermission() async {
    if (!Platform.isAndroid) return true;
    if (_permissionChecked) return _permissionGranted;
    _permissionChecked = true;
    try {
      _permissionGranted = await requestPermission();
    } catch (_) {
      _permissionGranted = false;
    }
    return _permissionGranted;
  }

  /// Show a download progress notification. Call with progress 0-1.
  /// Returns the notification ID so you can update/cancel it.
  Future<int> showDownloadProgress({
    required int id,
    required String gameName,
    required double progress,
    required int receivedBytes,
    required int totalBytes,
    String? status,
    int speed = 0,
  }) async {
    if (!Platform.isAndroid || !_initialized) return id;
    if (!await ensurePermission()) return id;
    if (_progressUpdatesInFlight.contains(id)) return id;

    final indeterminate = totalBytes <= 0;
    const maxProgress = 1000;
    final progressRatio = progress.isFinite
        ? progress.clamp(0.0, 1.0).toDouble()
        : 0.0;
    final currentProgress = totalBytes > 0
        ? (progressRatio * maxProgress).round().clamp(0, maxProgress).toInt()
        : 0;

    _progressUpdatesInFlight.add(id);
    try {
      await _plugin.show(
        id,
        "${status ?? '正在下载'}: $gameName",
        [if (totalBytes > 0) '${(progressRatio * 100).toStringAsFixed(0)}% · ${_fmtSize(receivedBytes)} / ${_fmtSize(totalBytes)}'
         else _fmtSize(receivedBytes), if (speed > 0) '${_fmtSize(speed)}/s'].join(' · '),
        NotificationDetails(
          android: AndroidNotificationDetails(
            "download_progress",
            "下载进度",
            channelDescription: "游戏下载进度通知",
            importance: Importance.low,
            priority: Priority.low,
            onlyAlertOnce: true,
            showProgress: true,
            indeterminate: indeterminate,
            maxProgress: maxProgress,
            progress: currentProgress,
            ongoing: true,
            autoCancel: false,
          ),
        ),
      );
    } finally {
      _progressUpdatesInFlight.remove(id);
    }
    return id;
  }

  /// Show completion notification.
  Future<void> showCompleted({
    required int id,
    required String gameName,
  }) async {
    if (!Platform.isAndroid || !_initialized) return;
    if (!await ensurePermission()) return;

    // Cancel the progress notification
    await _plugin.cancel(id);

    await _plugin.show(
      id + 10000, // different ID so it doesn't replace
      "下载完成",
      gameName,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          "download_complete",
          "下载完成",
          channelDescription: "游戏下载完成通知",
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        ),
      ),
    );
  }

  /// Cancel a notification.
  Future<void> cancel(int id) async {
    if (!Platform.isAndroid) return;
    await _plugin.cancel(id);
  }

  String _fmtSize(int bytes) {
    if (bytes < 1024) return "$bytes B";
    if (bytes < 1048576) return "${(bytes / 1024).toStringAsFixed(1)} KB";
    if (bytes < 1073741824) return "${(bytes / 1048576).toStringAsFixed(1)} MB";
    return "${(bytes / 1073741824).toStringAsFixed(1)} GB";
  }
}
