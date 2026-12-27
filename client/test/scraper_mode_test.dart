import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/models/game.dart';
import 'package:sena_repo/providers/game_provider.dart';
import 'package:sena_repo/providers/settings_provider.dart';
import 'package:sena_repo/providers/theme_provider.dart';
import 'package:sena_repo/screens/game_edit_screen.dart';
import 'package:sena_repo/screens/home_screen.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/widgets/new_game_dialog.dart';
import 'package:sena_repo/widgets/task_progress_actions.dart';

const origin = 'https://metadata.test';
http.Response mode(List<String> enabled) =>
    http.Response(jsonEncode({'enabled_scrapers': enabled}), 200);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'enabled_scrapers::$origin': '["steam"]',
    });
    FlutterSecureStorage.setMockInitialValues({});
    await ApiClient.clearTokens();
    await ApiClient.persistSessionInfo(
      accessToken: 'fixture',
      serverBaseUrl: origin,
    );
  });
  tearDown(ApiClient.clearTokens);

  Future<GameProvider> editor(
    WidgetTester tester,
    MockClientHandler handle,
  ) async {
    final provider = http.runWithClient(
      GameProvider.new,
      () => MockClient(handle),
    );
    await provider.api.connect('metadata.test', port: 443, useHttps: true);
    tester.view.physicalSize = const Size(450, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: provider),
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
          ChangeNotifierProvider(create: (_) => SettingsProvider()),
        ],
        child: MaterialApp(
          home: GameEditScreen(
            game: GameDetail.fromJson({'id': 1, 'name': ''}),
          ),
        ),
      ),
    );
    return provider;
  }

  testWidgets(
    'first tap after login waits for current mode; next opening sees reverse switch',
    (tester) async {
      final reply = Completer<http.Response>();
      var calls = 0;
      await editor(tester, (req) async {
        expect(req.url.path, '/api/settings/scraper');
        expect(req.headers['authorization'], 'Bearer fixture');
        return ++calls == 1 ? reply.future : mode(['steam']);
      });
      await tester.tap(find.text('下载元数据'));
      await tester.pump();
      await tester.tap(find.text('正在读取…'));
      expect(calls, 1);
      expect(find.text('选择元数据来源'), findsNothing);
      reply.complete(mode(['nextmoe']));
      await tester.pumpAndSettle();
      expect(find.text('搜索 NextMoe'), findsOneWidget);
      expect(find.text('选择元数据来源'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载元数据'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('搜索 Steam'), findsOneWidget);
      expect(find.text('选择元数据来源'), findsNothing);
    },
  );

  testWidgets('disabled sources cannot open an editor search', (tester) async {
    await editor(tester, (req) async => mode([]));
    await tester.tap(find.text('下载元数据'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('请先在扫描设置中启用至少一个刮削源'), findsOneWidget);
    expect(find.text('选择元数据来源'), findsNothing);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'server search compares aliases and can leave playtime unselected',
    (tester) async {
      await editor(tester, (req) async {
        if (req.url.path == '/api/settings/scraper') return mode(['vndb_kana']);
        expect(req.url.path, '/api/scrape/search');
        expect(req.url.queryParameters, {'q': 'v17', 'source': 'vndb_kana'});
        return http.Response(
          jsonEncode({
            'results': [
              {
                'title': 'Test Game',
                'alias': 'Another name',
                'length_minutes': 130,
                'tags': [],
              },
            ],
          }),
          200,
        );
      });
      await tester.tap(find.text('下载元数据'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'v17');
      await tester.tap(find.byTooltip('搜索'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Test Game').last);
      await tester.pumpAndSettle();
      expect(find.text('Another name'), findsOneWidget);
      await tester.drag(find.byType(ListView).last, const Offset(0, -420));
      await tester.pumpAndSettle();
      expect(find.text('2 小时 10 分'), findsOneWidget);
      final durationRow = find
          .ancestor(of: find.text('平均时长').last, matching: find.byType(Row))
          .first;
      final toggle = find.descendant(
        of: durationRow,
        matching: find.byType(Checkbox),
      );
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用所选'));
      await tester.pumpAndSettle();
      expect(find.text('2 小时 10 分'), findsNothing);
      expect(find.text('Another name'), findsOneWidget);
    },
  );

  testWidgets('job details show item reasons and retry the selected job once', (
    tester,
  ) async {
    int? retry;
    final calls = <String>[];
    final api = http.runWithClient(
      ApiClient.new,
      () => MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.url.path.endsWith('/items')) {
          return http.Response(
            jsonEncode({
              'id': 42,
              'retryable': 1,
              'has_more': false,
              'items': [
                {
                  'game_id': 16,
                  'name': 'Game',
                  'status': 'image_failed',
                  'message': 'Invalid cover',
                  'sources': ['steam'],
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{"job_id":43}', 200);
      }),
    );
    await api.connect('metadata.test', port: 443, useHttps: true);
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showTaskDetails(
                  context,
                  '刮削任务',
                  TaskControl(api, '/api/scrape/jobs/42', '', 42),
                  {'id': 42, 'status': 'completed'},
                  onScrapeRetry: (id) => retry = id,
                ),
                child: const Text('查看详情'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('查看详情'));
        await tester.pumpAndSettle();
        expect(find.text('#16 Game'), findsOneWidget);
        expect(find.text('图片失败 · Steam'), findsOneWidget);
        expect(find.text('Invalid cover'), findsOneWidget);
        await tester.tap(find.text('重试失败项 (1)'));
        await tester.pumpAndSettle();
        expect(retry, 43);
        expect(calls, [
          'GET /api/scrape/jobs/42/items',
          'POST /api/scrape/jobs/42/retry',
        ]);
        await tester.tap(find.text('确定'));
        await tester.pumpAndSettle();
      },
      () => MockClient(
        (req) async => http.Response('{"id":42,"status":"completed"}', 200),
      ),
    );
  });

  for (final error in ['network', 'timeout', 'invalid', 'unauthorized']) {
    testWidgets('editor rejects $error and allows a fresh retry', (
      tester,
    ) async {
      var calls = 0;
      await editor(tester, (_) async {
        if (++calls > 1) return mode(['nextmoe']);
        return switch (error) {
          'unauthorized' => http.Response('{}', 401),
          'invalid' => http.Response('{"enabled_scrapers":[null]}', 200),
          'timeout' => Completer<http.Response>().future,
          _ => throw http.ClientException('offline'),
        };
      });
      await tester.tap(find.text('下载元数据'));
      await tester.pump();
      if (error == 'timeout') await tester.pump(const Duration(seconds: 10));
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text(error == 'unauthorized' ? '登录已失效，请重新登录' : '无法读取刮削模式，请重试'),
        findsOneWidget,
      );
      expect(find.text('选择元数据来源'), findsNothing);
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载元数据'));
      await tester.pumpAndSettle();
      expect(find.text('搜索 NextMoe'), findsOneWidget);
    });
  }

  for (final change in ['server', 'session']) {
    testWidgets('discard scraper reply for previous $change', (tester) async {
      final reply = Completer<http.Response>();
      final provider = await editor(tester, (_) => reply.future);
      await tester.tap(find.text('下载元数据'));
      await tester.pump();
      if (change == 'server') {
        await provider.api.connect('other.test');
      } else {
        await tester.runAsync(ApiClient.clearTokens);
      }
      reply.complete(mode(['nextmoe']));
      await tester.pumpAndSettle();
      expect(find.text('搜索 NextMoe'), findsNothing);
      expect(find.text('选择元数据来源'), findsNothing);
      expect(find.text('下载元数据'), findsOneWidget);
    });
  }

  testWidgets('new entry auto-search waits for mode and uses only NextMoe', (
    tester,
  ) async {
    final reply = Completer<http.Response>();
    final searches = <String?>[];
    final api = http.runWithClient(
      ApiClient.new,
      () => MockClient((req) async {
        if (req.url.path == '/api/settings/scraper') return reply.future;
        expect(req.url.path, '/api/scrape/search');
        searches.add(req.url.queryParameters['source']);
        return http.Response('{"results":[]}', 200);
      }),
    );
    await api.connect('metadata.test', port: 443, useHttps: true);
    await tester.pumpWidget(
      MaterialApp(
        home: NewGameDialog(api: api, initialQuery: 'Fixture', title: '新建条目'),
      ),
    );
    await tester.pump();
    expect(searches, isEmpty);
    expect(find.text('Hikarinagi'), findsNothing);
    reply.complete(mode(['nextmoe']));
    await tester.pumpAndSettle();
    expect(searches, ['nextmoe']);
  });

  testWidgets('batch submits only NextMoe from the live mode', (tester) async {
    final reply = Completer<http.Response>();
    Map<String, dynamic>? submitted;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('is_admin', true);
    await http.runWithClient(
      () async {
        final provider = GameProvider();
        await provider.api.connect('metadata.test', port: 443, useHttps: true);
        await provider.loadGames();
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider.value(value: provider),
              ChangeNotifierProvider(create: (_) => ThemeProvider()),
              ChangeNotifierProvider(create: (_) => SettingsProvider()),
            ],
            child: const MaterialApp(home: HomeScreen()),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('多选'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Fixture').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('刮削'));
        await tester.pump();
        expect(find.text('批量刮削'), findsNothing);
        reply.complete(mode(['nextmoe']));
        await tester.pumpAndSettle();
        expect(find.byType(CheckboxListTile), findsOneWidget);
        expect(find.text('NextMoe'), findsOneWidget);
        await tester.tap(find.text('开始刮削'));
        await tester.pumpAndSettle();
        expect(submitted?['sources'], ['nextmoe']);
        expect(submitted?['game_ids'], [1]);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 11));
      },
      () => MockClient((req) async {
        if (req.url.path == '/api/games' &&
            req.url.queryParameters['page'] == '1') {
          return http.Response('[{"id":1,"name":"Fixture"}]', 200);
        }
        if (req.url.path == '/api/settings/scraper') return reply.future;
        if (req.url.path == '/api/agent/settings') {
          return http.Response('{"game_ask":false}', 200);
        }
        if (req.url.path == '/api/scrape/batch') {
          submitted = jsonDecode(req.body);
          return http.Response('{"job_id":1}', 200);
        }
        return http.Response('[]', 200);
      }),
    );
  });
}
