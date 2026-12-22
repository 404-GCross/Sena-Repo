import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/screens/agent_screen.dart';
import 'package:sena_repo/services/api_client.dart';

Future<void> withResults(
  WidgetTester tester,
  Map<String, dynamic> page,
  Future<void> Function() check,
) async {
  SharedPreferences.setMockInitialValues({});
  final api = ApiClient();
  await api.connect('localhost');
  await http.runWithClient(
    () async {
      await tester.pumpWidget(
        MaterialApp(home: AgentJobsScreen(api: api, jobId: 7)),
      );
      await tester.pumpAndSettle();
      await check();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    () => MockClient(
      (request) async => http.Response(
        jsonEncode({
          'id': 7,
          'kind': 'game',
          'status': 'running',
          'offset': int.parse(request.url.queryParameters['offset'] ?? '0'),
          'page_size': 30,
          'plan_known': true,
          'item_total': 2,
          'item_counts': {'failed': 1, 'scanning': 1},
          'bucket': request.url.queryParameters['bucket'],
          ...page,
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    ),
  );
}

void main() {
  testWidgets(
    'detailed results show missing artwork, evidence and scoped actions',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 820);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await withResults(
        tester,
        {
          'result_version': 2,
          'status': 'completed',
          'item_counts': {'incomplete': 1, 'review': 1},
          'items': [
            {
              'key': '18',
              'name': '待补游戏',
              'state': 'incomplete',
              'retry_artwork': ['background'],
              'records': [
                {
                  'id': 3,
                  'status': 'partial',
                  'summary': '已复用资料',
                  'data': {
                    'missing_fields': ['background'],
                    'artwork_issues': {'background': '来源没有候选'},
                    'image_retry_at': {
                      'background': 1800000000,
                      'cover': false,
                    },
                  },
                },
              ],
            },
          ],
        },
        () async {
          expect(find.text('待确认 1'), findsOneWidget);
          await tester.tap(find.text('待补全 1'));
          await tester.pumpAndSettle();
          expect(find.text('重试该分类'), findsOneWidget);
          await tester.tap(find.text('待补游戏'));
          await tester.pumpAndSettle();
          expect(find.textContaining('背景下次补查：'), findsOneWidget);
          expect(find.textContaining('来源没有候选'), findsOneWidget);
          expect(find.text('仅重试封面'), findsNothing);
          expect(find.text('仅重试背景'), findsOneWidget);
          expect(find.text('核对游戏资料'), findsOneWidget);
          expect(find.text('忽略此项'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    },
  );

  testWidgets('cover checks expand independently during a scan', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const game = 'Muv-Luv Alternative';
    final failed = {
      'key': '3',
      'name': game,
      'state': 'failed',
      'brief': '资料已处理 · 未找到匹配封面',
      'records': [
        {
          'id': 10,
          'status': 'nsfw_skipped',
          'summary': '无须检测',
          'data': {'name': game},
        },
        {
          'id': 11,
          'status': 'partial',
          'summary': '未找到匹配封面',
          'data': {
            'name': game,
            'source': 'nextmoe',
            'cover_checks': [
              for (var i = 1; i <= 16; i++)
                {
                  'source': 'nextmoe',
                  'cover': i,
                  'width': 600,
                  'height': 800,
                  'rejection': '作品或版本不符',
                  'printed_titles': ['マブラヴ $i'],
                },
              for (final source in ['vndb', 'bangumi', 'steam'])
                {'source': source, 'reason': '无候选图片'},
            ],
          },
        },
      ],
    };
    final scanning = {
      'key': '2',
      'name': '下一款',
      'state': 'scanning',
      'records': [],
    };
    final page = <String, dynamic>{
      'items': [scanning, failed],
    };
    await withResults(tester, page, () async {
      await tester.tap(find.text(game));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('部分识别：未找到匹配封面'), findsOneWidget);
      final covers = find.text('候选封面与依据');
      expect(find.text('无候选图片'), findsNothing);
      await tester.ensureVisible(covers);
      await tester.tap(covers);
      await tester.pumpAndSettle();
      expect(find.text('无候选图片'), findsNWidgets(3));
      page['items'] = [
        failed,
        {...scanning, 'name': '另一款'},
      ];
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('另一款'), findsOneWidget);
      expect(find.text('作品或版本不符 · マブラヴ 16'), findsOneWidget);
      await tester.ensureVisible(covers);
      await tester.tap(covers);
      await tester.pumpAndSettle();
      expect(find.text('无候选图片'), findsNothing);
      expect(find.text('资料来源：nextmoe'), findsOneWidget);
      await tester.ensureVisible(find.text(game).first);
      await tester.tap(find.text(game).first);
      await tester.pumpAndSettle();
      expect(covers, findsNothing);
      await tester.tap(find.text(game));
      await tester.pumpAndSettle();
      expect(covers, findsOneWidget);
      expect(find.text('无候选图片'), findsNothing);
      await tester.ensureVisible(find.text('失败 1'));
      await tester.tap(find.text('失败 1'));
      await tester.pumpAndSettle();
      expect(covers, findsNothing);
      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();
      expect(covers, findsOneWidget);
      expect(find.text('无候选图片'), findsNothing);
    });
  });

  testWidgets(
    'expanded results stay separate across polling and the success group',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 960);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final patch = {
        'key': 'sp_test',
        'name': '补丁 A',
        'state': 'failed',
        'records': [
          {
            'id': 23,
            'status': 'review',
            'summary': '需要核实',
            'data': {
              'patch': {
                'game_name': '示例游戏',
                'patch_dir': 'update',
                'target_dir': 'data',
              },
            },
          },
        ],
      };
      final completed = {
        'key': 'sp_done',
        'name': '补丁 B',
        'state': 'success',
        'records': [
          {'id': 24, 'status': 'applied', 'summary': '已保存规则'},
        ],
      };
      final page = <String, dynamic>{
        'kind': 'patch',
        'item_counts': {'failed': 1, 'success': 1},
        'items': [patch, completed],
      };
      await withResults(tester, page, () async {
        for (final title in ['补丁 A', '已成功 1 项', '补丁 B']) {
          await tester.ensureVisible(find.text(title));
          await tester.tap(find.text(title));
          await tester.pumpAndSettle();
        }
        page['status'] = 'completed';
        page['has_more'] = true;
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(find.text('扫描完成'), findsOneWidget);
        expect(find.text('复制源目录：update\n游戏内目标：data'), findsOneWidget);
        expect(find.text('已自动应用：已保存规则'), findsOneWidget);
        await tester.tap(find.text('补丁 A'));
        await tester.pumpAndSettle();
        expect(find.text('示例游戏'), findsNothing);
        expect(find.text('已自动应用：已保存规则'), findsOneWidget);
        await tester.ensureVisible(find.text('下一页'));
        page['has_more'] = false;
        page['items'] = [
          patch,
          {...completed, 'key': 'sp_next', 'name': '补丁 C'},
        ];
        await tester.tap(find.text('下一页'));
        await tester.pumpAndSettle();
        expect(find.text('本页成功 1 项'), findsOneWidget);
        expect(find.text('已自动应用：已保存规则'), findsNothing);
        expect(find.text('补丁 C'), findsNothing);
        page['has_more'] = true;
        page['items'] = [patch, completed];
        await tester.tap(find.text('上一页'));
        await tester.pumpAndSettle();
        expect(find.text('已自动应用：已保存规则'), findsOneWidget);
      });
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );

  testWidgets('a file in preparation details can be selected and copied', (
    tester,
  ) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await withResults(
      tester,
      {
        'bucket': 'preparation',
        'status': 'completed',
        'items': [
          {
            'key': '1',
            'name': '目录检查',
            'state': 'failed',
            'records': [
              {
                'id': 1,
                'status': 'unmatched',
                'summary': '待核实',
                'data': {
                  'files': ['ExampleArchive'],
                },
              },
            ],
          },
        ],
      },
      () async {
        await tester.tap(find.text('目录检查'));
        await tester.pumpAndSettle();
        final file = find.text('ExampleArchive');
        await tester.ensureVisible(file);
        await tester.longPressAt(tester.getTopLeft(file) + const Offset(30, 9));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy'));
        await tester.pumpAndSettle();
        expect(copied, 'ExampleArchive');
      },
    );
  });

  testWidgets(
    'a malformed record does not hide usable evidence or enable invalid actions',
    (tester) async {
      await withResults(
        tester,
        {
          'status': 'completed',
          'items': [
            {
              'key': '4',
              'name': '历史条目',
              'state': 'failed',
              'records': [
                {'id': 9, 'status': 'partial', 'data': 'invalid'},
                {
                  'status': 'partial',
                  'summary': '旧版结果',
                  'data': {
                    'groups': [
                      null,
                      {'name': '可读条目', 'source': 'steam', 'evidence': '已核实'},
                    ],
                    'cover_checks': [
                      null,
                      {
                        'source': 'vndb',
                        'width': 120,
                        'reason': '作品不符',
                        'printed_titles': 0,
                      },
                    ],
                  },
                },
              ],
            },
            {'key': '5', 'name': '空条目', 'state': 'waiting'},
          ],
        },
        () async {
          await tester.tap(find.text('空条目'));
          await tester.pumpAndSettle();
          expect(find.text('尚无处理记录'), findsOneWidget);
          await tester.tap(find.text('历史条目'));
          await tester.pumpAndSettle();
          expect(find.textContaining('该条记录解析失败'), findsOneWidget);
          expect(find.text('可读条目'), findsOneWidget);
          expect(find.text('忽略此项'), findsNothing);
          final covers = find.text('候选封面与依据');
          await tester.ensureVisible(covers);
          await tester.tap(covers);
          await tester.pumpAndSettle();
          expect(find.text('vndb'), findsOneWidget);
          expect(find.text('作品不符'), findsOneWidget);
          expect(find.textContaining('× null'), findsNothing);
        },
      );
    },
  );

  testWidgets(
    'result filters survive refresh and follow the final failed bucket',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      final api = ApiClient();
      await api.connect('localhost');
      var active = true;
      final requested = <String>[];
      final mock = MockClient((req) async {
        final filter = req.url.queryParameters['bucket'] ?? 'all';
        requested.add(filter);
        final bucket = !active && filter == 'scanning' ? 'failed' : filter;
        final rows = [
          if (active)
            {
              'key': '2',
              'name': '正在分析的游戏',
              'state': 'scanning',
              'brief': '校验封面',
              'records': [],
            },
          {
            'key': '3',
            'name': '缺图游戏',
            'state': 'failed',
            'brief': '未找到匹配封面',
            'records': [],
          },
          {
            'key': '1',
            'name': '横封游戏',
            'state': 'success',
            'brief': '已用横版封面',
            'records': [],
          },
        ];
        return http.Response(
          jsonEncode({
            'id': 7,
            'kind': 'scrape',
            'status': active ? 'running' : 'completed',
            'calls': 8,
            'tokens': 120,
            'message': '模型依据',
            'offset': 0,
            'page_size': 30,
            'has_more': false,
            'bucket': bucket,
            'item_total': active ? 3 : 2,
            'plan_known': true,
            'preparation_count': 0,
            'current_item': active
                ? {'kind': 'game', 'key': '2', 'name': '正在分析的游戏'}
                : null,
            'item_counts': {
              'success': 1,
              'failed': 1,
              if (active) 'scanning': 1,
            },
            'items': rows
                .where((r) => bucket == 'all' || r['state'] == bucket)
                .toList(),
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(home: AgentJobsScreen(api: api, jobId: 7)),
        );
        await tester.pumpAndSettle();
        expect(find.text('正在扫描：正在分析的游戏'), findsOneWidget);
        expect(find.text('已成功 1 项'), findsOneWidget);
        expect(find.textContaining('120 Token'), findsNothing);
        await tester.tap(find.text('成功 1'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect(requested.last, 'success');
        expect(find.text('横封游戏'), findsOneWidget);
        expect(find.text('缺图游戏'), findsNothing);
        await tester.tap(find.text('任务详情'));
        await tester.pumpAndSettle();
        expect(find.textContaining('120 Token'), findsOneWidget);
        await tester.tap(find.text('关闭').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('扫描中'));
        await tester.pumpAndSettle();
        active = false;
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
        expect(find.text('扫描中'), findsNothing);
        expect(find.text('缺图游戏'), findsOneWidget);
        expect(find.text('横封游戏'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }, () => mock);
    },
  );
}
