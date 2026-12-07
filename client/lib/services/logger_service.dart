// Scoped, file-based logger.
//
// Records are written as JSON Lines under a scope derived from the verified
// server + account, so one account never reads another account's history.
// Severity (INFO/WARN/ERROR) is separate from [LogVisibility].

import "dart:convert";
import "dart:io";

import "package:flutter/foundation.dart";
import "package:path_provider/path_provider.dart";

import "../models/log_models.dart";

class LogReadException implements Exception {
  final String message;
  const LogReadException(this.message);
  @override
  String toString() => message;
}

String _storageReason(Object error) {
  final code = error is FileSystemException ? error.osError?.errorCode : null;
  return switch (code) {
    5 || 13 => '无权访问应用日志目录',
    28 || 112 => '设备存储空间不足',
    int value => '文件系统错误（$value）',
    _ => '应用存储不可用（${error.runtimeType}）',
  };
}

class LoggerService {
  static final LoggerService _instance = LoggerService._();
  factory LoggerService() => _instance;
  static const _defaultPartBytes = 10 * 1024 * 1024;
  final int _partBytes;
  final bool _debugEnabled;
  LoggerService._() : _partBytes = _defaultPartBytes, _debugEnabled = kDebugMode;
  @visibleForTesting
  LoggerService.inDirectory(Directory directory, {int partBytes = _defaultPartBytes, bool debugEnabled = false})
      : assert(partBytes > 0), _partBytes = partBytes, _debugEnabled = debugEnabled, _logDir = directory.path;

  String? _logDir;
  String? _activeDay;
  int _part = 0;
  static Future<void> _writeQueue = Future<void>.value();
  LogContext? _context;
  String _deviceSession = "";
  String? _cachedDeviceSession;

  /// Null while logging works; a message once writes start failing.
  final ValueNotifier<String?> storageStatus = ValueNotifier<String?>(null);

  void setContext(LogContext? context) {
    _context = context;
  }

  LogContext? get context => _context;

  String get deviceSession {
    if (_deviceSession.isEmpty) {
      _deviceSession = _cachedDeviceSession ??
          "device-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}";
      _cachedDeviceSession = _deviceSession;
    }
    return _deviceSession;
  }

  LogContext get effectiveContext =>
      _context ??
      LogContext(
          serverKey: "device", accountScope: "", sessionId: deviceSession);

  Future<String> get _dir async {
    if (_logDir != null) return _logDir!;
    final appDir = await getApplicationSupportDirectory();
    final root = Directory("${appDir.path}${Platform.pathSeparator}logs");
    await root.create(recursive: true);
    return _logDir = root.path;
  }

  String _dayStamp(DateTime value) {
    final d = "${value.year}-${value.month.toString().padLeft(2, "0")}-"
        "${value.day.toString().padLeft(2, "0")}";
    return d;
  }

  String _scopeDir(String root, LogContext context) {
    final sep = Platform.pathSeparator;
    if (context.accountScope.isEmpty) {
      return "$root${sep}device${sep}${context.sessionId}";
    }
    return "$root${sep}scoped${sep}${context.serverKey}"
        "${sep}${context.accountScope}";
  }

  /// Structured entry point. New code should prefer this over [info]/[warn].
  Future<void> record(
    LogLevel level,
    String event,
    String message, {
    String module = "app",
    LogVisibility visibility = LogVisibility.personal,
    LogContext? origin,
    Map<String, Object?> fields = const {},
    String? taskId,
    String? requestId,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level == LogLevel.debug && !_debugEnabled) return Future<void>.value();
    final context = origin ?? effectiveContext;
    final record = LogRecord(
      timestamp: DateTime.now(),
      level: level,
      visibility: visibility,
      context: context,
      module: module,
      event: event,
      message: _sanitize(message),
      requestId: requestId,
      taskId: taskId,
      error: error == null ? null : failureReason(error),
      fields: _sanitizeFields(fields),
    );
    var line = jsonEncode(record.toJson());
    if (stackTrace != null && level == LogLevel.error) {
      line = line.replaceFirst(
        RegExp(r"\}$"),
        ',"stack":${jsonEncode(_sanitize(stackTrace.toString()))}}',
      );
    }
    final writeTask = _writeQueue.catchError((_) {}).then(
          (_) => _writeLine(line, record.timestamp, context),
        );
    _writeQueue = writeTask;
    return writeTask;
  }

  Future<T> action<T>(String module, String event, String label, Future<T> Function() run, {
    String Function(T)? describe,
    bool Function(T)? succeeded,
    LogVisibility visibility = LogVisibility.personal,
    Map<String, Object?> fields = const {},
  }) async {
    final origin = effectiveContext;
    final timer = Stopwatch()..start();
    final T result;
    try {
      result = await run();
    } catch (error) {
      record(LogLevel.error, event, '$label 失败',
          module: module, fields: {...fields, 'duration_ms': timer.elapsedMilliseconds},
          origin: origin, error: error, visibility: visibility);
      rethrow;
    }
    final ok = succeeded?.call(result) ?? true;
    final outcome = describe?.call(result) ?? (ok ? '已完成' : '未完成');
    record(ok ? LogLevel.info : LogLevel.warning, event, '$label：$outcome',
        module: module, fields: {...fields, 'duration_ms': timer.elapsedMilliseconds},
        origin: origin, visibility: visibility);
    return result;
  }

  Future<void> _writeLine(
    String line,
    DateTime timestamp,
    LogContext context,
  ) async {
    try {
      final root = await _dir;
      final dir = _scopeDir(root, context);
      await Directory(dir).create(recursive: true);
      final day = '$dir${Platform.pathSeparator}${_dayStamp(timestamp)}';
      if (_activeDay != day) {
        final parts = await _dayParts(File('$day.jsonl'));
        _part = parts.isEmpty ? 0 : _partIndex(parts.first);
        _activeDay = day;
      }
      final bytes = utf8.encode('$line\n');
      while (true) {
        final suffix = _part == 0 ? '' : '.${_part.toString().padLeft(6, '0')}';
        final file = File('$day$suffix.jsonl');
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type != FileSystemEntityType.file && type != FileSystemEntityType.notFound) {
          throw const FileSystemException('日志文件不可写');
        }
        final length = type == FileSystemEntityType.file ? await file.length() : 0;
        if (length == 0 || length + bytes.length <= _partBytes) {
          await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
          break;
        }
        _part++;
      }
      if (storageStatus.value != null) storageStatus.value = null;
    } catch (e) {
      final message = "日志写入失败：${_storageReason(e)}";
      if (storageStatus.value == null) {
        storageStatus.value = message;
        // Console fallback so the failure is not completely silent.
        debugPrint(message);
      }
    }
  }

  /// Waits for queued writes; call before exporting or exiting normally.
  Future<void> flush() => _writeQueue.catchError((_) {});

  // ── legacy convenience API ───────────────────────────────────────────────

  Future<void> log(
    String level,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    final parsed = switch (level) {
      "DEBUG" => LogLevel.debug,
      "ERROR" => LogLevel.error,
      "WARN" => LogLevel.warning,
      _ => LogLevel.info,
    };
    return record(
      parsed,
      "app",
      message,
      error: error,
      stackTrace: stackTrace,
    );
  }

  void info(String message) => log("INFO", message);
  void debug(String message) => log('DEBUG', message);
  void warn(String message, [Object? e, StackTrace? stackTrace]) =>
      log("WARN", message, e, stackTrace);
  void error(String message, [Object? e, StackTrace? stackTrace]) =>
      log("ERROR", message, e, stackTrace);

  void httpResult(String method, Uri? uri, {
    required int durationMs,
    required LogContext origin,
    String? label,
    int? status,
    int attempt = 1,
    bool retrying = false,
    Object? error,
    StackTrace? stackTrace,
    LogVisibility visibility = LogVisibility.personal,
  }) {
    final LogLevel level;
    final String event;
    if (retrying) {
      level = LogLevel.warning;
      event = 'http.retry';
    } else if (error != null) {
      level = LogLevel.error;
      event = 'http.error';
    } else if (status != null && status >= 300 && status != 304) {
      level = LogLevel.warning;
      event = status < 400 ? 'http.redirect' : 'http.response_error';
    } else {
      final read = method == 'GET' || method == 'HEAD' || method == 'OPTIONS';
      level = read ? LogLevel.debug : LogLevel.info;
      event = 'http.response';
    }
    if (level == LogLevel.debug && !_debugEnabled) return;

    final target = label ?? _httpTarget(uri);
    record(level, event, '$method $target${retrying ? '，将重试' : ''}',
        module: 'network', origin: origin, visibility: visibility,
        fields: {'status': status, 'duration_ms': durationMs, if (retrying || attempt > 1) 'attempt': attempt},
        error: error, stackTrace: stackTrace);
  }

  String _httpTarget(Uri? url) {
    if (url == null || url.host.isEmpty || (url.scheme != 'http' && url.scheme != 'https')) return 'HTTP';
    final parts = url.path.split('/').skip(1).toList();
    const resources = {'agent', 'auth', 'backup', 'download', 'file-sources', 'files', 'games',
      'health', 'oauth', 'platforms', 'roots', 'scrape', 'settings', 'setup', 'steam', 'tags'};
    if (parts.length >= 2 && parts.first == 'api' && resources.contains(parts[1])) {
      const operations = {'background', 'backup', 'batch', 'cancel', 'clear-and-refresh', 'configure',
        'cover', 'export', 'game-names', 'ignore', 'import', 'jobs', 'link', 'manifest', 'merge', 'move',
        'order', 'patch-roots', 'patch-type-keywords', 'patches', 'profile', 'refresh', 'refresh-all',
        'rescrape', 'rescrape-all', 'results', 'retry', 'rules', 'scan', 'scan-patches', 'scraper',
        'search', 'settings', 'stop', 'test', 'upload', 'users', 'versions'};
      final route = parts.skip(2).map((part) => operations.contains(part) ? part : ':value');
      return '${url.origin}/${['api', parts[1], ...route].join('/')}';
    }
    return url.origin;
  }

  String redact(String value) => _sanitize(value);

  String failureReason(Object error) {
    if (error is FileSystemException) return '${error.runtimeType}（系统错误 ${error.osError?.errorCode ?? '-'}）';
    if (error is ProcessException) return '外部程序执行失败（退出码 ${error.errorCode}）';
    if (error is FormatException) return '数据格式无效';
    // Older JSONL records escaped newlines before writing errors and may include tool output.
    final first = error.toString().split(RegExp(r'[\r\n]|\\[rn]')).first;
    final safe = redact(first.replaceAll(RegExp(r'https?://\S+', caseSensitive: false), '[链接]'));
    return safe.length > 320 ? '${safe.substring(0, 320)}…' : safe;
  }

  // ── reading (always scoped) ──────────────────────────────────────────────

  List<String> _viewerDirs(String root, LogViewerAccess access) => [
        _scopeDir(
            root,
            LogContext(
                serverKey: access.serverKey,
                accountScope: access.accountScope,
                sessionId: access.sessionId)),
        '$root${Platform.pathSeparator}device${Platform.pathSeparator}${access.sessionId}',
      ];

  static final _dailyName = RegExp(r'^(\d{4}-\d{2}-\d{2})(?:\.(\d{6,}))?\.jsonl$');

  int _partIndex(File file) => int.tryParse(_dailyName.firstMatch(file.uri.pathSegments.last)?.group(2) ?? '') ?? 0;

  Stream<File> _logFiles(String dir) async* {
    try {
      await for (final entity in Directory(dir).list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.jsonl')) yield entity;
      }
    } on PathNotFoundException catch (e) {
      if (e.osError?.errorCode != 2 && !(Platform.isWindows && e.osError?.errorCode == 3)) rethrow;
    }
  }

  Future<List<File>> _dayParts(File base) async {
    final name = base.uri.pathSegments.last;
    final day = _dailyName.firstMatch(name)?.group(1);
    if (day == null || name != '$day.jsonl') return [base];
    final parts = await _logFiles(base.parent.path)
        .where((f) => _dailyName.firstMatch(f.uri.pathSegments.last)?.group(1) == day).toList();
    return parts..sort((a, b) => _partIndex(b).compareTo(_partIndex(a)));
  }

  Future<List<LogFileInfo>> listFiles(LogViewerAccess access) async {
    if (!access.isUsable) return const [];
    try {
      await flush();
      final root = await _dir;
      final sep = Platform.pathSeparator;
      final dirs = _viewerDirs(root, access);
      final files = <LogFileInfo>[];
      for (final dir in dirs) {
        final sizes = <String, int>{};
        await for (final file in _logFiles(dir)) {
          final name = file.uri.pathSegments.last;
          final day = _dailyName.firstMatch(name)?.group(1);
          final group = day == null ? name : '$day.jsonl';
          sizes[group] = (sizes[group] ?? 0) + await file.length();
        }
        for (final entry in sizes.entries) {
          files.add(LogFileInfo(path: '$dir$sep${entry.key}', name: entry.key, day: _dayFromName(entry.key), size: entry.value));
        }
      }
      files.sort((a, b) => b.name.compareTo(a.name));
      return files;
    } catch (e) {
      throw LogReadException('无法列出日志文件：${_storageReason(e)}');
    }
  }

  DateTime? _dayFromName(String name) {
    final match = RegExp(r"^(\d{4})-(\d{2})-(\d{2})\.jsonl$").firstMatch(name);
    if (match == null) return null;
    return DateTime.tryParse(
      "${match.group(1)}-${match.group(2)}-${match.group(3)}",
    );
  }

  Future<List<LogRecord>> readEntries(
    LogViewerAccess access,
    LogFileInfo file, {
    int limit = 500,
    DateTime? before,
  }) => _readEntries(access, file, limit: limit, before: before);

  Future<List<LogRecord>> _readEntries(LogViewerAccess access, LogFileInfo file, {int? limit, DateTime? before}) async {
    if (!access.isUsable) return const [];
    try {
      final source = File(file.path);
      if (!_viewerDirs(await _dir, access).contains(source.parent.path) ||
          await FileSystemEntity.type(file.path, followLinks: false) ==
              FileSystemEntityType.link) {
        throw const LogReadException('文件不在当前账号的日志范围内');
      }
      final parts = await _dayParts(source);
      if (parts.isEmpty) throw const LogReadException('日志文件不存在');
      final records = <LogRecord>[];
      bool parsedAny = false;
      bool hasContent = false;
      for (final part in parts) {
        final lines = part.openRead().transform(utf8.decoder).transform(const LineSplitter());
        await for (final line in lines) {
          if (line.trim().isEmpty) continue;
          hasContent = true;
          final parsed = _parseLine(line);
          if (parsed == null) continue;
          parsedAny = true;
          if (!access.canRead(parsed)) continue;
          if (before != null && !parsed.timestamp.isBefore(before)) continue;
          records.add(parsed);
        }
        if (limit != null && records.length >= limit) break;
      }
      if (!parsedAny && hasContent) {
        throw const LogReadException('日志文件格式无法识别');
      }
      records.sort((a, b) => b.timestamp.compareTo(a.timestamp));
      if (limit != null && records.length > limit) {
        return records.sublist(0, limit);
      }
      return records;
    } on LogReadException {
      rethrow;
    } catch (e) {
      throw LogReadException('无法读取日志文件：${_storageReason(e)}');
    }
  }

  Future<String> exportEntries(
    LogViewerAccess access, {
    String? query,
  }) async {
    if (!access.isUsable) return "";
    final needle = (query ?? "").trim().toLowerCase();
    final lines = <String>[];
    for (final file in (await listFiles(access)).reversed) {
      final entries = await _readEntries(access, file);
      for (final entry in entries.reversed) {
        if (needle.isNotEmpty && !entry.raw.toLowerCase().contains(needle)) {
          continue;
        }
        lines.add(entry.raw);
      }
    }
    return lines.join("\n");
  }

  LogRecord? _parseLine(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map) return null;
      if (decoded['error'] != null) decoded['error'] = failureReason(decoded['error']);
      return LogRecord.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  void _warnOnce(String message, Object error) {
    if (storageStatus.value != null) return;
    final text = "$message：${_storageReason(error)}";
    storageStatus.value = text;
    debugPrint(text);
  }

  // ── redaction ────────────────────────────────────────────────────────────

  String _sanitize(String value) => _redact(value)
      .replaceAll("\r", r"\r")
      .replaceAll("\n", r"\n")
      .replaceAll(RegExp(r"\s+"), " ")
      .trim();

  Map<String, Object?> _sanitizeFields(Map<String, Object?> fields) {
    final cleaned = <String, Object?>{};
    fields.forEach((key, value) {
      if (value == null) return;
      if (value is String) {
        cleaned[key] = _sanitize(value);
      } else if (value is num || value is bool) {
        cleaned[key] = value;
      } else if (value is List) {
        cleaned[key] =
            value.take(20).map((item) => _sanitize(item.toString())).toList();
      } else {
        cleaned[key] = _sanitize(value.toString());
      }
    });
    return cleaned;
  }

  String _redact(String value) {
    const sensitiveKeys =
        r"token|access_token|refresh_token|password|passwd|pwd|key|api_key|"
        r"secret|client_secret|signature|sign|sig|auth|authorization|username|"
        r"account|email|code|session|cookie";
    var redacted = value
        .replaceAll(
            RegExp(r"Bearer\s+[A-Za-z0-9._~+/=-]+", caseSensitive: false),
            "Bearer [REDACTED]")
        .replaceAll(
            RegExp(r"Basic\s+[A-Za-z0-9._~+/=-]+", caseSensitive: false),
            "Basic [REDACTED]");

    redacted = redacted.replaceAllMapped(
      RegExp(r"(Authorization\s*[:=]\s*)[^,\s}]+", caseSensitive: false),
      (match) => "${match.group(1)}[REDACTED]",
    );
    redacted = redacted.replaceAllMapped(
      RegExp("([?&](?:$sensitiveKeys)=)[^&\\s]+", caseSensitive: false),
      (match) => "${match.group(1)}[REDACTED]",
    );
    redacted = redacted.replaceAllMapped(
      RegExp("(%3[f&](?:$sensitiveKeys)%3[dD])[^%&\\s]+", caseSensitive: false),
      (match) => "${match.group(1)}[REDACTED]",
    );
    redacted = redacted.replaceAllMapped(
      RegExp("(^|[^A-Za-z0-9_])((?:$sensitiveKeys)\\s*[:=]\\s*)[^,\\s}]+",
          caseSensitive: false),
      (match) => "${match.group(1)}${match.group(2)}[REDACTED]",
    );
    return redacted.replaceAllMapped(
      RegExp("([\"'](?:$sensitiveKeys)[\"']\\s*:\\s*)([\"'])[^\"']*([\"'])",
          caseSensitive: false),
      (match) =>
          "${match.group(1)}${match.group(2)}[REDACTED]${match.group(3)}",
    );
  }

  Future<void> cleanOldLogs({LogViewerAccess? access}) {
    final cleanup = _writeQueue.catchError((_) {}).then((_) => _cleanOldLogs(access));
    _writeQueue = cleanup;
    return cleanup;
  }

  Future<void> _cleanOldLogs(LogViewerAccess? access) async {
    try {
      final root = await _dir;
      final cutoff = DateTime.now().subtract(const Duration(days: 7));
      final candidates = access == null
          ? Directory(root).list(recursive: true, followLinks: false)
          : access.isUsable
              ? Stream.fromIterable(_viewerDirs(root, access)).asyncExpand(_logFiles)
              : const Stream<File>.empty();
      await for (final entity in candidates) {
        if (entity is! File) continue;
        if (!entity.path.endsWith(".jsonl") && !entity.path.endsWith(".log")) {
          continue;
        }
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          try {
            await entity.delete();
          } catch (e) {
            if (access != null) rethrow;
            _warnOnce("清理旧日志失败", e);
          }
        }
      }
    } catch (e) {
      if (access != null) throw LogReadException('清理日志失败：${_storageReason(e)}');
      _warnOnce("清理旧日志失败", e);
    }
  }

  Future<String> get logDirPath async => await _dir;
}
