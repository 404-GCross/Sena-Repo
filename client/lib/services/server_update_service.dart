import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/log_models.dart';
import 'api_client.dart';
import 'api_response_utils.dart';
import 'logged_http.dart' as http;
import 'logger_service.dart';

const updateChannels = {'release': '正式版', 'beta': '测试版', 'dev': '开发版'};

class UpdateTarget {
  final String channel, currentSha, sha, version, date, notes, blocked;
  UpdateTarget(this.currentSha, Map data)
    : channel = data['channel'] as String,
      sha = data['sha'] as String,
      version = data['version'] as String,
      date = data['date'] as String,
      notes = data['notes'] as String,
      blocked = data['blocked'] as String;

  Map<String, String> get confirmation => {
    'channel': channel,
    'current_sha': currentSha,
    'target_sha': sha,
    'target_version': version,
  };
}

class ServerUpdateTask {
  final String id, status, stage, version, message;
  final bool backup;
  final DateTime time;
  final int? stageIndex, startedAt, stageStartedAt;
  final int _serverTime;
  final DateTime _received = DateTime.now();
  final Map detail, download;

  ServerUpdateTask(Map data, {int? serverTime})
    : id = data['id'] as String,
      status = data['status'] as String,
      stage = data['stage'] as String,
      version = data['version'] as String,
      message = data['message'] as String,
      backup = data['backup'] == true,
      stageIndex = data['stage_index'] as int?,
      startedAt = data['started_at'] as int?,
      stageStartedAt = data['stage_started_at'] as int?,
      _serverTime = serverTime ?? DateTime.now().millisecondsSinceEpoch ~/ 1000,
      detail = data['detail'] is Map ? data['detail'] : const {},
      download = data['download'] is Map ? data['download'] : const {},
      time = DateTime.fromMillisecondsSinceEpoch(
        (data['updated_at'] as int) * 1000,
      );

  bool get running => status == 'running';
  int get _updatedAt => time.millisecondsSinceEpoch ~/ 1000;
  int get _now => running
      ? _serverTime + DateTime.now().difference(_received).inSeconds
      : _updatedAt;
  int get elapsed => _now - (startedAt ?? _updatedAt);
  int get stageElapsed => _now - (stageStartedAt ?? _updatedAt);
  int get lastProgress => _now - _updatedAt;
  int get done => detail['done'] as int? ?? 0;
  int get total => detail['total'] as int? ?? 0;
  double? get fraction => total > 0 ? (done / total).clamp(0.0, 1.0) : null;
  Map get transfer => stage == 'download' ? detail : download;
  String? get retry => transfer['retry'] as String?;
  String get label => switch (status) {
    'running' => '更新中',
    'success' => '更新成功',
    'rolled_back' => '已回滚',
    'recovery_required' => '需要手动恢复',
    _ => '更新失败',
  };
}

class ServerUpdateService extends ChangeNotifier {
  final ApiClient api;
  final (int, int) _scope;
  final String _pref;
  ServerUpdateService(this.api)
    : _scope = api.sessionScope,
      _pref =
          'server_update_check_${stableLogKey('${api.baseUrl}:${api.cachedUserId}')}';

  String deployment = '', version = '', channel = '', arch = '', _sha = '';
  bool busy = false, loading = false, automatic = true, reconnecting = false;
  String? error;
  UpdateTarget? target;
  ServerUpdateTask? task;
  Timer? _timer;
  DateTime? _offlineSince;
  bool _disposed = false;
  Future<void> Function(ServerUpdateTask result)? onResult;

  bool get current => !_disposed && api.sessionScope == _scope;
  bool get visible => current && deployment.isNotEmpty;
  bool get supported => deployment == 'systemd';
  bool get running => task?.running == true;
  bool get available =>
      target != null &&
      target!.blocked.isEmpty &&
      (target!.sha != _sha || target!.channel != channel);

  void _ensureSession() {
    if (!current) throw AuthException('服务器或登录账号已切换，请重新打开设置');
  }

  Future<Map<String, dynamic>> _request(
    String path, {
    Map<String, String>? body,
  }) async {
    _ensureSession();
    final client = http.Client();
    final uri = Uri.parse('${api.baseUrl}/api/server-update/$path');
    final request = http.Request(body == null ? 'GET' : 'POST', uri)
      ..followRedirects = false
      ..headers.addAll({
        ...api.headers,
        'Content-Type': 'application/json',
        'Cache-Control': 'no-cache',
      });
    if (body != null) request.body = jsonEncode(body);
    try {
      Future<http.Response> send() async {
        final stream = path == 'status'
            ? await client.send(request)
            : await http.sendLogged(
                client,
                request,
                label: '服务端更新',
                visibility: LogVisibility.management,
              );
        return http.Response.fromStream(stream);
      }

      final response = path == 'status'
          ? await http.taskPollLog.observe(
              uri,
              () => send().timeout(const Duration(seconds: 6)),
            )
          : await send().timeout(const Duration(seconds: 55));
      _ensureSession();
      if (response.statusCode == 403 || response.statusCode == 401) {
        throw AuthException('需要部署者授权的管理员账号，请检查登录状态');
      }
      if (response.statusCode == 404 && path == 'status' && !running) {
        return {'deployment': 'legacy'};
      }
      checkResponse(response, fallbackMessage: '无法获取服务端更新信息');
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } finally {
      client.close();
    }
  }

  Future<void> setAutomatic(bool value) async {
    _ensureSession();
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(_pref, value)) throw Exception('保存启动检查设置失败');
    _ensureSession();
    automatic = value;
    notifyListeners();
  }

  Future<void> refresh({
    bool startup = false,
    bool statusOnly = false,
    bool manual = false,
    String? selected,
  }) async {
    if (!current || loading) return;
    _timer?.cancel();
    loading = true;
    if (manual || selected != null) notifyListeners();
    final pending = running ? task : null;
    ServerUpdateTask? result;
    try {
      final prefs = await SharedPreferences.getInstance();
      automatic = prefs.getBool(_pref) ?? true;
      if (startup && !automatic) return;
      final data = await _request('status');
      _ensureSession();
      final nextTask = data['task'] is Map
          ? ServerUpdateTask(
              data['task'],
              serverTime: data['server_time'] as int?,
            )
          : null;
      if (pending != null && nextTask == null) {
        throw const ApiResponseException('暂时无法确认更新结果');
      }
      deployment = data['deployment'] as String;
      version = data['version'] as String? ?? '';
      channel = data['channel'] as String? ?? '';
      arch = data['arch'] as String? ?? '';
      _sha = data['current_sha'] as String? ?? '';
      busy = data['busy'] == true;
      task = nextTask;
      error = null;
      reconnecting = false;
      _offlineSince = null;
      if (!supported || target?.currentSha != _sha || running) target = null;
      if (pending != null && !running) {
        if (task?.id == pending.id) result = task;
        target = null;
      } else if (supported && !running && !statusOnly) {
        final use = selected ?? channel;
        final response = await _request('check?channel=$use&refresh=$manual');
        final preview = UpdateTarget(
          response['current_sha'] as String,
          response['target'] as Map,
        );
        if (preview.currentSha != _sha || preview.channel != use) {
          throw const ApiResponseException('安装版本已变化，请重新检查');
        }
        target = preview;
      }
    } on AuthException catch (e) {
      deployment = '';
      task = null;
      target = null;
      error = e.message;
    } catch (e) {
      if (pending != null) {
        _offlineSince ??= DateTime.now();
        reconnecting = true;
        if (DateTime.now().difference(_offlineSince!) >
            const Duration(minutes: 5)) {
          error = '暂时无法确认更新结果，请检查服务器并刷新状态。';
        }
      } else {
        if (selected == null) target = null;
        error = e is ApiResponseException ? e.message : '无法检查更新，请检查服务器连接';
      }
    } finally {
      loading = false;
      if (current) {
        notifyListeners();
        if (running && error == null) _schedule();
      }
    }
    if (current && result != null) await onResult?.call(result);
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(
      Duration(seconds: reconnecting ? 4 : 2),
      () => refresh(statusOnly: true),
    );
  }

  Future<void> start(UpdateTarget confirmed) async {
    _ensureSession();
    if (busy ||
        running ||
        loading ||
        !supported ||
        !available ||
        target != confirmed) {
      throw const ApiResponseException('更新条件已变化，请重新检查');
    }
    loading = true;
    notifyListeners();
    try {
      final data = await LoggerService().action<Map<String, dynamic>>(
        'server',
        'server.update.start',
        '提交服务端更新',
        () => _request('start', body: confirmed.confirmation),
        visibility: LogVisibility.management,
        fields: {'channel': confirmed.channel, 'version': confirmed.version},
        describe: (data) => '任务 ${data['task']['id']}',
      );
      _ensureSession();
      task = ServerUpdateTask(data['task'] as Map);
      error = null;
      _schedule();
    } finally {
      loading = false;
      if (current) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    onResult = null;
    _timer?.cancel();
    super.dispose();
  }
}
