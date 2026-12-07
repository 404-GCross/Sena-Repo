import 'dart:convert';

import 'api_client.dart';
import '../models/log_models.dart';
import 'api_response_utils.dart';
import 'logged_http.dart' as http;
import 'logger_service.dart';
import 'task_poll_log.dart';

class AgentService {
  final ApiClient api;
  final String origin;
  final int generation;
  AgentService(this.api)
    : origin = api.baseUrl,
      generation = ApiClient.sessionGeneration;

  void checkSession() {
    if (origin != api.baseUrl || generation != ApiClient.sessionGeneration) {
      throw AuthException('服务器或账号已切换，请重新打开智能体页面');
    }
  }

  Future<dynamic> request(String method, String path, [Object? body]) {
    if (method == 'GET') return _request(method, path, body);
    final segments = Uri.parse(path).pathSegments;
    final label = switch (segments) {
      ['settings'] => '保存智能体设置',
      ['test'] => '测试模型工具调用',
      ['jobs'] => '提交智能体任务',
      ['jobs', _, 'retry'] => '重试智能体任务',
      ['jobs', _, 'cancel'] => '请求停止智能体任务',
      ['results', ..., 'ignore'] => '忽略智能体分析结果',
      _ => null,
    };
    if (label == null) return _request(method, path, body);
    return LoggerService().action<dynamic>('agent', 'agent.operation', label,
        () => _request(method, path, body, logHttp: false),
        visibility: LogVisibility.management,
        describe: (data) => data is Map && data['id'] is int && data['status'] is String
            ? '任务 #${data['id']} · ${data['status']}' : '已完成');
  }

  Future<Map<String, dynamic>> configurePatch(
    String key,
    Map<String, dynamic> body,
    String requestId,
  ) async => Map<String, dynamic>.from(
    await _request(
      'POST',
      '/patches/${Uri.encodeComponent(key)}/configure',
      body,
      requestId: requestId,
    ),
  );

  Future<dynamic> _request(
    String method,
    String path,
    Object? body, {
    String? requestId,
    bool logHttp = true,
  }) async {
    checkSession();
    final client = http.Client();
    try {
      final req =
          http.Request(method, Uri.parse('${api.baseUrl}/api/agent$path'))
            ..followRedirects = false
            ..headers.addAll({
              'Content-Type': 'application/json',
              ...api.headers,
            });
      if (body != null) req.body = jsonEncode(body);
      if (requestId != null) req.headers['X-Request-ID'] = requestId;
      Future<http.Response> send({bool log = true}) async {
        final stream = log
            ? await http.sendLogged(client, req, label: 'agent $method')
            : await client.send(req);
        return http.Response.fromStream(stream);
      }

      const timeout = Duration(seconds: 320);
      final polling = method == 'GET' && TaskPollLog.matches(req.url);
      final response = polling
          ? await http.taskPollLog.observe(
              req.url,
              () => send(log: false).timeout(timeout),
            )
          : await send(log: requestId == null && logHttp).timeout(timeout);
      checkSession();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final data = tryDecodeJsonMap(response.body);
        throw Exception(
          data?['detail'] is String
              ? data!['detail']
              : '智能体请求失败（${response.statusCode}）',
        );
      }
      return jsonDecode(response.body);
    } finally {
      client.close();
    }
  }

  Future<Map<String, dynamic>> settings() async =>
      Map<String, dynamic>.from(await request('GET', '/settings'));

  Future<void> save(Map<String, dynamic> settings) async {
    final data = Map<String, dynamic>.from(settings)
      ..remove('has_api_key')
      ..remove('has_proxy_password')
      ..remove('revision');
    await request('PUT', '/settings', data);
  }
}
