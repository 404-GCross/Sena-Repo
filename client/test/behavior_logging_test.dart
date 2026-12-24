import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sena_repo/models/log_models.dart';
import 'package:sena_repo/services/agent_result_reader.dart';
import 'package:sena_repo/services/agent_service.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/logger_service.dart';
import 'log_test_support.dart';
import 'package:sena_repo/services/scrape_service.dart';
import 'package:sena_repo/services/steam_service.dart';
import 'package:sena_repo/services/task_poll_log.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const access = LogViewerAccess(
    serverKey: 'server',
    accountScope: 'first',
    sessionId: 'session',
    management: true,
  );
  late Directory root;
  late LoggerService logger;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('sena-behavior-');
    logger = LoggerService.inDirectory(root)
      ..setContext(
        const LogContext(
          serverKey: 'server',
          accountScope: 'first',
          sessionId: 'session',
        ),
      );
  });
  tearDown(() async {
    await logger.flush();
    await root.delete(recursive: true);
  });

  test('malformed agent results are isolated and logged once per change', () async {
    final reader = AgentResultReader(logger);
    final page = {
      'items': [
        {'key': 'private-directory', 'records': 'private payload'},
        {'key': '2', 'records': [{'status': 'cached', 'summary': '保留记录'}]},
      ],
    };
    final rows = reader.read(7, page);
    expect(rows.first['records'].single['summary'], '该条记录解析失败');
    expect(rows.last['records'].single['summary'], '保留记录');
    reader.read(7, page);
    await logger.flush();
    final entries = await logger.readEntries(access, (await logger.listFiles(access)).single);
    final warning = entries.single;
    expect(warning.event, 'agent.results.invalid');
    expect(warning.taskId, '7');
    expect(warning.fields['invalid_fields'], ['records']);
    expect(warning.visibility, LogVisibility.management);
    expect(warning.raw, isNot(contains('private')));
  });

  test(
    'export joins patch stages and actual decision without inventory or paths',
    () async {
      final game = await Directory('${root.path}/private-install').create();
      await File('${game.path}/private.asset').writeAsString('');
      const message = '匹配到 2 种不同的复制方案；未调用模型，请手动配置。';
      final match = PatchMatch(
        appId: '42',
        gameName: 'test',
        installDir: 'test',
        patchAvailable: true,
        patchLookupKey: 'sp_1234567812345678',
        patchFilename: 'sample.zip',
        patchSize: 12,
      );
      late String requestId;
      final response = await http.runWithClient(
        () => SteamService.configureLocalPatch(
          AgentService(ApiClient()),
          match,
          game.path,
          (_) {},
          logger: logger,
        ),
        () => MockClient((request) async {
          requestId = request.headers['X-Request-ID']!;
          expect(jsonDecode(request.body)['game_files'], ['private.asset']);
          return http.Response(
            jsonEncode({
              'status': 'pending',
              'message': message,
                'diagnostics': {'model_called': false, 'candidate_count': 2, 'duration_ms': 7},
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      expect(response['message'], message);
      final logs = await logger.exportEntries(access, query: requestId);
      expect(logs.split('\n'), hasLength(4));
      for (final expected in [
        'sample.zip',
        '读取游戏目录',
        '服务端读取本地补丁',
        message,
        'model_called: false',
        'candidate_count: 2',
        'server_duration_ms: 7',
      ]) {
        expect(logs, contains(expected));
      }
      expect(logs, isNot(contains('private')));
    },
  );

  test(
    'polls keep transitions and a failure/recovery summary, excluding response payloads',
    () async {
      final poll = TaskPollLog(logger);
      final url = Uri.parse('https://example.invalid/api/agent/jobs?offset=0');
      Future<void> send(
        String status, {
        int code = 200,
        int progress = 0,
      }) async {
        await poll.observe(
          url,
          () async => http.Response(
            jsonEncode([
              {
                'id': 7,
                'status': status,
                'progress': progress,
                'message': 'private content',
              },
            ]),
            code,
          ),
        );
      }

      for (var i = 0; i < 20; i++) {
        await send('running', progress: i);
      }
      for (var i = 0; i < 3; i++) {
        await send('', code: 503);
      }
      await send('completed');
      await send('completed');
      final logs = (await logger.exportEntries(access)).split('\n');
      expect(logs, hasLength(4));
      expect(logs[0], contains('7: running'));
      expect(logs[1], contains('HTTP 503'));
      expect(logs[2], contains('consecutive_failures: 3'));
      expect(logs[3], contains('7: completed'));
      expect(logs.join(), isNot(contains('private content')));
    },
  );

  test(
    'a local action finishes in its original account after a switch',
    () async {
      final answer = Completer<bool>();
      final pending = logger.action(
        'files',
        'folder.open',
        '打开目录',
        () => answer.future,
        succeeded: (ok) => ok,
      );
      logger.setContext(
        const LogContext(
          serverKey: 'server',
          accountScope: 'second',
          sessionId: 'other',
        ),
      );
      answer.complete(false);
      expect(await pending, false);
      expect(await logger.exportEntries(access), contains('打开目录：未完成'));
      expect(
        await logger.exportEntries(
          const LogViewerAccess(
            serverKey: 'server',
            accountScope: 'second',
            sessionId: 'other',
            management: true,
          ),
        ),
        isEmpty,
      );
    },
  );

  test(
    'an empty search, a rejected query and malformed data export different outcomes',
    () async {
      for (final response in [
        http.Response('{"results":[]}', 200),
        http.Response('private-response', 503),
        http.Response('private-response', 200),
      ]) {
        final rows = await http.runWithClient(
          () => ScrapeService.search(
            'vndb_kana',
            'private-search',
            logger: logger,
          ),
          () => MockClient((_) async => response),
        );
        expect(rows, isEmpty);
      }
      final logs = (await logger.exportEntries(
        access,
        query: 'scrape.search',
      )).split('\n');
      expect(logs, hasLength(3));
      expect(logs[0], contains('[INFO]'));
      expect(logs[0], contains('返回 0 个候选'));
      expect(logs[1], contains('[WARN]'));
      expect(logs[1], contains('HTTP 503'));
      expect(logs[2], contains('FormatException'));
      expect(logs.join(), isNot(contains('private-')));
    },
  );

  test(
    'existing JSONL errors and task IDs survive export without signed links',
    () async {
      await logger.record(LogLevel.warning, 'retry', '等待重试', taskId: 'task-42');
      final file = File((await logger.listFiles(access)).single.path);
      final legacy = jsonDecode(await file.readAsString()) as Map;
      legacy['error'] =
          r'HTTP 503 https://example.invalid/private/signature?token=secret\nresponse body';
      await file.writeAsString('${jsonEncode(legacy)}\n');
      final output = await logger.exportEntries(access, query: 'task-42');
      expect(output, contains('HTTP 503'));
      for (final private in ['secret', 'signature', 'response body']) {
        expect(output, isNot(contains(private)));
      }
    },
  );

  test(
    'release logs keep request failures, retries and writes; debug logs retain successful reads',
    () async {
      final url = Uri.parse(
        'https://user:password@origin.test/api/games/private-name?sign=secret',
      );
      final origin = logger.effectiveContext;
      logger.httpResult(
        'GET',
        url,
        origin: origin,
        durationMs: 20,
        status: 200,
      );
      logger.httpResult(
        'PUT',
        url,
        origin: origin,
        durationMs: 30,
        status: 200,
      );
      logger.httpResult(
        'GET',
        url,
        origin: origin,
        durationMs: 40,
        status: 503,
        retrying: true,
      );
      logger.httpResult(
        'HEAD',
        url,
        origin: origin,
        durationMs: 50,
        status: 404,
      );
      final debug = LoggerService.inDirectory(root, debugEnabled: true);
      debug.httpResult('GET', url, origin: origin, durationMs: 60, status: 200);
      await debug.flush();
      final text = await logger.exportEntries(access);
      expect(text.split('\n'), hasLength(4));
      expect(text, contains('[INFO] network/http.response PUT'));
      expect(text, contains('[WARN] network/http.retry GET'));
      expect(text, contains('[WARN] network/http.response_error HEAD'));
      expect(text, contains('[DEBUG] network/http.response GET'));
      for (final private in ['private-name', 'password', 'user:', 'secret']) {
        expect(text, isNot(contains(private)));
      }
    },
  );

  test(
    'rotated parts remain one day in the viewer across restarts, filtering and cleanup',
    () async {
      LoggerService reopen() =>
          LoggerService.inDirectory(root, partBytes: 640)
            ..setContext(logger.context);
      var writer = reopen();
      for (int i = 0; i < 8; i++) {
        if (i == 4) writer = reopen();
        await writer.record(
          LogLevel.info,
          'test',
          '条目 $i',
          visibility: i.isOdd
              ? LogVisibility.management
              : LogVisibility.personal,
        );
      }
      const personal = LogViewerAccess(
        serverKey: 'server',
        accountScope: 'first',
        sessionId: 'session',
        management: false,
      );
      final day = (await writer.listFiles(personal)).single;
      final dir = File(day.path).parent;
      final parts = await dir
          .list()
          .where((part) => part is File)
          .cast<File>()
          .toList();
      expect(parts.length, greaterThan(1));
      expect(parts.length, lessThan(8));
      expect(await Future.wait(parts.map((f) => f.length())), everyElement(lessThanOrEqualTo(640)));
      expect(
        day.size,
        (await Future.wait(
          parts.map((f) => f.length()),
        )).reduce((a, b) => a + b),
      );
      final entries = await writer.readEntries(personal, day, limit: 2);
      expect(entries.map((r) => r.message), ['条目 6', '条目 4']);
      final older = await writer.readEntries(
        personal,
        day,
        before: entries.last.timestamp,
      );
      expect(older.map((r) => r.message), ['条目 2', '条目 0']);
      expect((await writer.exportEntries(access)).split('\n'), hasLength(8));
      final old = DateTime.now().subtract(const Duration(days: 8));
      for (final part in parts) {
        await part.setLastModified(old);
      }
      await writer.cleanOldLogs(access: access);
      expect(await writer.listFiles(access), isEmpty);
    },
  );
}
