import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/providers/theme_provider.dart';
import 'package:sena_repo/screens/server_update_screen.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/server_update_service.dart';

http.Response reply(Object body, [int code = 200]) => http.Response(
  jsonEncode(body),
  code,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

final oldSha = 'a' * 40;
final newSha = 'b' * 40;
final status = {
  'deployment': 'systemd',
  'current_sha': oldSha,
  'version': 'dev-aaaaaaa',
  'channel': 'dev',
  'arch': 'x86_64',
};
final task = {
  'id': 'a123',
  'status': 'running',
  'stage': 'restart',
  'message': '正在重启服务端',
  'version': 'dev-bbbbbbb',
  'updated_at': 1783000000,
  'backup': true,
};

http.Response preview(String channel) => reply({
  'current_sha': oldSha,
  'target': {
    'channel': channel,
    'version': channel == 'dev' ? 'dev-bbbbbbb' : 'v1.2.0',
    'sha': newSha,
    'date': '2026-12-23',
    'notes': '修复游戏库扫描',
    'blocked': '',
  },
});

Future<ServerUpdateService> connect() async {
  final api = ApiClient();
  await api.connect('localhost');
  final service = ServerUpdateService(api);
  addTearDown(service.dispose);
  return service;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets(
    'download reports the real source, transfer, inactivity and retry on a phone',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 720);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      var now = 1783000002;
      var finished = false;
      await http.runWithClient(
        () async {
          final service = await connect();
          await service.refresh(statusOnly: true);
          await t.pumpWidget(
            ChangeNotifierProvider(
              create: (_) => ThemeProvider(),
              child: MaterialApp(home: ServerUpdateScreen(service: service)),
            ),
          );
          expect(find.text('阶段 2 / 6'), findsOneWidget);
          expect(find.textContaining('官方源：连续 10 秒无传输进展'), findsOneWidget);
          expect(find.textContaining('128.0 KiB/s'), findsOneWidget);
          expect(find.textContaining('78 / 156 个对象 · 50%'), findsOneWidget);
          expect(find.text('总耗时 22 秒'), findsOneWidget);
          expect(
            t
                .widget<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator),
                )
                .value,
            .5,
          );
          now += 5;
          await t.pump(const Duration(seconds: 2));
          await t.pump();
          expect(find.textContaining('7 秒 未收到新的传输进度'), findsOneWidget);
          expect(find.textContaining('KiB/s'), findsNothing);
          finished = true;
          await t.pump(const Duration(seconds: 2));
          await t.pumpAndSettle();
          await t.ensureVisible(find.text('最近一次更新'));
          await t.tap(find.text('最近一次更新'));
          await t.pumpAndSettle();
          await t.tap(find.text('查看详情'));
          await t.pumpAndSettle();
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is SelectableText &&
                  widget.data?.contains('结束阶段：下载服务端') == true,
            ),
            findsOneWidget,
          );
          expect(t.takeException(), isNull);
        },
        () => MockClient(
          (req) async => reply({
            ...status,
            'server_time': now,
            'task': {
              ...task,
              'stage': 'download',
              'stage_index': 2,
              'started_at': 1782999980,
              'stage_started_at': 1782999990,
              'backup': false,
              'message': finished ? '下载失败' : '镜像源 · 下载服务端文件',
              'status': finished ? 'failed' : 'running',
              'detail': {
                'source': 'mirror',
                'attempt': 2,
                'attempts': 2,
                'done': 78,
                'total': 156,
                'bytes': 204800,
                'speed': 131072,
                'retry': '官方源：连续 10 秒无传输进展',
              },
            },
          }),
        ),
      );
    },
  );

  testWidgets(
    'release selection only previews until confirmed and survives a short window',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 540);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final submitted = <Map>[];
      await http.runWithClient(
        () async {
          final service = await connect();
          await service.refresh(statusOnly: true);
          await t.pumpWidget(
            ChangeNotifierProvider(
              create: (_) => ThemeProvider(),
              child: MaterialApp(home: ServerUpdateScreen(service: service)),
            ),
          );
          await t.pumpAndSettle();
          expect(find.text('发现新版本'), findsOneWidget);
          await t.ensureVisible(find.text('更新通道'));
          await t.tap(find.text('更新通道'));
          await t.pumpAndSettle();
          await t.tap(find.text('正式版'));
          await t.tap(find.text('查看目标版本'));
          await t.pumpAndSettle();
          expect(service.channel, 'dev');
          expect(service.target!.channel, 'release');
          expect(submitted, isEmpty);
          await t.ensureVisible(find.text('切换并更新'));
          await t.tap(find.text('切换并更新'));
          await t.pumpAndSettle();
          expect(find.text('确认更新').hitTestable(), findsOneWidget);
          await t.tap(find.text('取消'));
          await t.pumpAndSettle();
          expect(submitted, isEmpty);
          await t.tap(find.text('切换并更新'));
          await t.pumpAndSettle();
          await t.tap(find.text('确认更新'));
          await t.pump();
          await t.pump(const Duration(milliseconds: 400));
          expect(submitted.single, {
            'channel': 'release',
            'current_sha': oldSha,
            'target_sha': newSha,
            'target_version': 'v1.2.0',
          });
          expect(service.running, isTrue);
          expect(t.takeException(), isNull);
          await t.pumpWidget(const SizedBox.shrink());
          await t.pump(const Duration(seconds: 2));
          expect(service.running, isFalse);
          expect(service.version, 'v1.2.0');
          expect(service.channel, 'release');
        },
        () => MockClient((req) async {
          expect(req.followRedirects, isFalse);
          if (req.url.path.endsWith('/status')) {
            if (submitted.isEmpty) return reply(status);
            return reply({
              ...status,
              'channel': 'release',
              'current_sha': newSha,
              'version': 'v1.2.0',
              'task': {...task, 'version': 'v1.2.0', 'status': 'success'},
            });
          }
          if (req.url.path.endsWith('/check')) {
            return preview(req.url.queryParameters['channel']!);
          }
          expect(req.method, 'POST');
          submitted.add(jsonDecode(req.body));
          return reply({
            'task': {...task, 'version': 'v1.2.0'},
          }, 202);
        }),
      );
    },
  );

  testWidgets(
    'restart reconnects without replaying installation and reports rollback once',
    (t) async {
      int posts = 0, requests = 0;
      await http.runWithClient(
        () async {
          final service = await connect();
          final events = <String>[];
          service.onResult = (result) async {
            events.add(result.status);
          };
          await service.refresh();
          await service.start(service.target!);
          await t.pump(const Duration(seconds: 2));
          expect(service.reconnecting, isTrue);
          await t.pump(const Duration(seconds: 4));
          expect(service.reconnecting, isFalse);
          expect(service.running, isFalse);
          expect(service.version, 'dev-aaaaaaa');
          expect(events, ['rolled_back']);
          await t.pump(const Duration(seconds: 5));
          expect(requests, 3);
          expect(posts, 1);
        },
        () => MockClient((req) async {
          if (req.method == 'POST') {
            posts++;
            return reply({'task': task}, 202);
          }
          if (req.url.path.endsWith('/check')) return preview('dev');
          requests++;
          if (requests == 1) return reply(status);
          if (requests == 2) throw http.ClientException('restarting');
          return reply({
            ...status,
            'task': {...task, 'status': 'rolled_back', 'stage': 'rollback'},
          });
        }),
      );
    },
  );

  testWidgets(
    'access denial hides controls and switching accounts invalidates the preview',
    (t) async {
      var allowed = true;
      await http.runWithClient(
        () async {
          final service = await connect();
          await service.refresh();
          final target = service.target!;
          allowed = false;
          await service.refresh(statusOnly: true);
          expect(service.visible, isFalse);
          expect(service.target, isNull);
          await service.api.connect('another.example');
          await expectLater(
            service.start(target),
            throwsA(isA<AuthException>()),
          );
        },
        () => MockClient((req) async {
          expect(req.method, 'GET');
          if (!allowed) return reply({}, 403);
          return req.url.path.endsWith('/check')
              ? preview('dev')
              : reply(status);
        }),
      );
    },
  );

  testWidgets('Docker and legacy servers only show host instructions', (
    t,
  ) async {
    for (final legacy in [false, true]) {
      await http.runWithClient(
        () async {
          final service = await connect();
          await service.refresh();
          await t.pumpWidget(
            ChangeNotifierProvider(
              create: (_) => ThemeProvider(),
              child: MaterialApp(home: ServerUpdateScreen(service: service)),
            ),
          );
          await t.pumpAndSettle();
          expect(find.text(legacy ? '首次启用远程更新' : '请在宿主机上更新'), findsOneWidget);
          expect(find.text('更新通道'), findsNothing);
          expect(find.text('立即更新'), findsNothing);
          await t.pumpWidget(const SizedBox.shrink());
        },
        () => MockClient((req) async {
          expect(req.url.path, '/api/server-update/status');
          return legacy
              ? reply({}, 404)
              : reply({...status, 'deployment': 'docker'});
        }),
      );
    }
  });
}
