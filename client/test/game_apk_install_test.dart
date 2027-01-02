import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/providers/theme_provider.dart';
import 'package:sena_repo/screens/download_manager_screen.dart';
import 'package:sena_repo/screens/game_detail_screen.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/download_service.dart';
import 'package:sena_repo/widgets/app_dialog.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String> getApplicationSupportPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.github.senarepo/installer');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final paths = PathProviderPlatform.instance;
  late Directory root;
  late DownloadTask apk;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('sena-apk-');
    PathProviderPlatform.instance = _Paths(root);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    const origin = 'https://library.test';
    await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 1, serverBaseUrl: origin);
    await http.runWithClient(() async {
      final service = DownloadService();
      await service.ready;
      apk = service.startDownload(
        serverBaseUrl: origin,
        authToken: null,
        authUserId: 1,
        gameId: 3,
        versionId: 4,
        fileName: '直装版 1.0.APK',
        gameName: '测试游戏',
        companyName: 'Studio',
        installRelative: 'Games/${'游戏目录/' * 10}直装版 1.0.APK',
        downloadUrl: '$origin/api/files/4',
      );
      await service.tasks.firstWhere((_) => !apk.state.active).timeout(const Duration(seconds: 10));
      expect(apk.state, DownloadStatus.done, reason: apk.error);
      expect(apk.isApk, isTrue);
    }, () => MockClient((_) async => http.Response('fixture', 200)));
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  tearDownAll(() async {
    PathProviderPlatform.instance = paths;
    await root.delete(recursive: true);
  });

  Future<void> open(
    WidgetTester tester,
    DownloadTask task, {
    TargetPlatform platform = TargetPlatform.android,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: platform),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showAppDialog<void>(
                context: context,
                builder: (_) => GameDownloadProgressDialog(task: task),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('the Android completion dialog installs the saved file once even with a long path', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 420);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final calls = <MethodCall>[];
    final response = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return response.future;
    });
    await open(tester, apk);
    expect(find.text('APK 下载完成'), findsOneWidget);
    expect(find.text('下载并解压完成'), findsNothing);
    expect(find.text(apk.outputPath!), findsOneWidget);
    expect(find.text('关闭').hitTestable(), findsOneWidget);
    expect(calls, isEmpty);
    await tester.tap(find.text('安装'));
    await tester.pump();
    await tester.tap(find.text('安装'));
    expect(calls.single.method, 'installApk');
    expect(calls.single.arguments, {'filePath': apk.outputPath});
    response.complete(true);
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(GameDownloadProgressDialog), findsNothing);
  });

  testWidgets('permission settings allow a manual retry and a missing APK keeps the dialog open', (
    tester,
  ) async {
    var requests = 0;
    messenger.setMockMethodCallHandler(channel, (_) async {
      if (++requests == 1) return false;
      throw PlatformException(code: 'APK_UNAVAILABLE', message: 'private native details');
    });
    await open(tester, apk);
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(find.text('需要安装权限'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(find.textContaining('安装包不存在'), findsOneWidget);
    expect(find.textContaining('private native details'), findsNothing);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('安装').hitTestable(), findsOneWidget);
  });

  testWidgets('download manager still opens the same APK after closing the dialog', (tester) async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    await tester.pumpWidget(
      ChangeNotifierProvider(
        create: (_) => ThemeProvider(),
        child: MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: const DownloadManagerScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('安装'));
    await tester.tap(find.text('安装'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'installApk');
    expect(calls.single.arguments['filePath'], apk.outputPath);
  });

  testWidgets('desktop APKs and Android archives do not offer the Android installer', (
    tester,
  ) async {
    await open(tester, apk, platform: TargetPlatform.linux);
    expect(find.text('APK 下载完成'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await open(
      tester,
      DownloadTask(
        gameId: 1,
        versionId: 1,
        fileName: 'game.zip',
        downloadUrl: '',
        gameName: 'game',
        companyName: 'studio',
        status: 'done',
        outputPath: '/Games/game',
      ),
    );
    expect(find.text('下载并解压完成'), findsOneWidget);
    expect(find.text('安装'), findsNothing);
  });
}
