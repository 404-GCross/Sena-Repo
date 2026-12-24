import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/log_models.dart';
import 'logger_service.dart';

class _PollState {
  Map<String, String>? tasks;
  int failures = 0;
  String? lastError;
  DateTime? failedSince;
  int lastCompleted = 0;
}

class TaskPollLog {
  TaskPollLog(this.logger);
  final LoggerService logger;
  final _states = <Uri, _PollState>{};
  LogContext? _context;
  int _sequence = 0;

  static final _route = RegExp(
    r'/api/(?:agent/jobs(?:/[0-9]+)?|roots/scan-status|steam/scan-patches/status|scrape/jobs(?:/[0-9]+)?|server-update/status)$',
  );

  static bool matches(Uri url) => _route.hasMatch(url.path);

  Future<http.Response> observe(
    Uri url,
    Future<http.Response> Function() send,
  ) async {
    final context = logger.context;
    if (!identical(context, _context)) {
      _states.clear();
      _context = context;
    }
    final state = _states.remove(url) ?? _PollState();
    _states[url] = state;
    if (_states.length > 64) _states.remove(_states.keys.first);
    final sequence = ++_sequence;
    final endpoint = _route.firstMatch(url.path)!.group(0)!;
    bool current() =>
        identical(context, logger.context) &&
        identical(_states[url], state) &&
        sequence >= state.lastCompleted;

    void failed(String reason) {
      if (!current()) return;
      state.lastCompleted = sequence;
      state.failedSince ??= DateTime.now();
      state.failures++;
      if (state.lastError != reason || state.failures % 20 == 0) {
        logger.record(
          LogLevel.warning,
          'poll.failed',
          '$endpoint 状态查询失败：$reason',
          module: 'network',
          fields: {'consecutive_failures': state.failures},
        );
      }
      state.lastError = reason;
    }

    final http.Response response;
    try {
      response = await send();
    } catch (error) {
      failed('${error.runtimeType}');
      rethrow;
    }
    if (!current()) return response;
    if (response.statusCode != 200) {
      failed('HTTP ${response.statusCode}');
      return response;
    }
    final Map<String, String> tasks;
    try {
      final data = jsonDecode(response.body);
      if (endpoint.endsWith('/server-update/status') && data is Map) {
        final job = data['task'];
        tasks = _taskStates(job ?? []);
        if (job is Map &&
            const {
              'check',
              'backup',
              'download',
              'prepare',
              'restart',
              'verify',
              'rollback',
            }.contains(job['stage'])) {
          tasks.updateAll((_, value) => '$value / ${job['stage']}');
        }
      } else {
        tasks = _taskStates(data);
      }
    } on FormatException {
      failed('响应中没有有效的任务状态');
      return response;
    }
    state.lastCompleted = sequence;
    if (state.failures > 0) {
      logger.record(
        LogLevel.info,
        'poll.recovered',
        '$endpoint 状态查询已恢复',
        module: 'network',
        fields: {
          'consecutive_failures': state.failures,
          'outage_ms': DateTime.now()
              .difference(state.failedSince!)
              .inMilliseconds,
        },
      );
      state.failures = 0;
      state.failedSince = null;
      state.lastError = null;
    }
    final previous = state.tasks;
    final changes = tasks.entries.where((e) => previous?[e.key] != e.value);
    final removed =
        previous?.keys.where((id) => !tasks.containsKey(id)).length ?? 0;
    if (previous == null || changes.isNotEmpty || removed > 0) {
      logger.record(
        LogLevel.info,
        'poll.state',
        '$endpoint 任务状态更新',
        module: 'network',
        fields: {
          'tasks': tasks.length,
          if (changes.isNotEmpty)
            'changed': changes
                .take(20)
                .map((e) => '${e.key}: ${e.value}')
                .toList(),
          if (removed > 0) 'left_view': removed,
        },
      );
    }
    state.tasks = tasks;
    return response;
  }

  static Map<String, String> _taskStates(dynamic data) {
    final result = <String, String>{};
    for (final row in data is List ? data : [data]) {
      if (row is! Map || row['status'] is! String) {
        throw const FormatException();
      }
      final id = row['run_id'] ?? row['id'];
      final safeId =
          id is int ||
          (id is String && RegExp(r'^[a-fA-F0-9-]{1,64}$').hasMatch(id));
      final status = row['status'];
      result[safeId ? '$id' : '任务'] =
          const {
            'idle',
            'pending',
            'running',
            'stopping',
            'completed',
            'success',
            'rolled_back',
            'recovery_required',
            'cancelled',
            'interrupted',
            'failed',
          }.contains(status)
          ? status
          : 'unknown';
    }
    return result;
  }
}
