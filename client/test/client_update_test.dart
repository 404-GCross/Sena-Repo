import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/providers/theme_provider.dart';
import 'package:sena_repo/screens/update_center_screen.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/client_update/installer.dart';
import 'package:sena_repo/services/client_update/transfer.dart';
import 'package:sena_repo/services/client_update_service.dart';
import 'package:sena_repo/services/server_update_service.dart';

final _old = 'a' * 40;
final _next = 'b' * 40;
final _digest = sha256.convert(utf8.encode('abcdef')).toString();

Map<String, dynamic> _published(
  String tag, {
  int code = 50,
  bool draft = false,
  bool digest = true,
}) {
  final version = tag == 'dev-release' ? 'dev-bbbbbbb' : tag;
  return {
    'tag_name': tag,
    'draft': draft,
    'published_at': '2026-12-24T15:52:40Z',
    'name': '发布 $version',
    'body':
        '提交: [bbbbbbb](https://github.com/404-GCross/Sena-Repo/commit/$_next)\n## 本次更新\n- 测试更新\n## 下载说明\n文件列表\n<!-- android-version-code: $code -->',
    'assets': [
      for (final entry in [
        'Android_${version}_universal.apk',
        if (tag == 'dev-release') 'macOS_${version}_universal.dmg',
        'Linux_${version}_arm64.tar.gz',
        'Linux_${version}_amd64.AppImage',
        'Windows_${version}_amd64_Setup.exe',
        'Windows_${version}_amd64.zip',
      ])
        {
          'name': 'Sena-Repo_$entry',
          'size': 6,
          'state': 'uploaded',
          'digest': digest ? 'sha256:$_digest' : null,
        },
    ],
  };
}

ClientReleaseCatalog _catalog({
  String status = 'ahead',
  bool digest = true,
  int code = 50,
  List<String>? paths,
  String? tagCommit,
}) {
  return ClientReleaseCatalog(
    client: () => MockClient((r) async {
      expect(r.url.host, 'api.github.com');
      expect(r.headers['authorization'], isNull);
      paths?.add(r.url.path);
      final path = r.url.path;
      final Object json = path.contains('/git/ref/')
          ? {
              'object': {'type': 'commit', 'sha': tagCommit ?? _next},
            }
          : path.contains('/compare/')
          ? {'status': status}
          : path.endsWith('dev-release')
          ? _published('dev-release', digest: digest, code: code)
          : [
              _published('dev-release'),
              _published('v1.0.0-beta.4', draft: true),
              _published('v1.0.0-beta.3', code: 12),
              _published('v1.2.0'),
            ];
      return http.Response.bytes(utf8.encode(jsonEncode(json)), 200);
    }),
  );
}

class _Installer extends ClientInstaller {
  _Installer(this.root, this.device);
  final Directory root;
  final ClientBuild device;
  int installs = 0;
  @override
  Future<Directory> cache() async => root;
  @override
  Future<ClientBuild> detect() async => device;
  @override
  Future<String?> startup() async => null;
  @override
  Future<String?> install(ClientBuild build, ClientRelease target, File file) async {
    installs++;
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final device = ClientBuild(ClientPackage.apk, 'arm64', commit: _old, androidCode: 40);
  setUp(() => SharedPreferences.setMockInitialValues({'client_update_channel': 'dev'}));

  test('Mac preview selects the same verified DMG for both architectures and never a different platform', () async {
    for (final arch in ['arm64', 'x86_64']) {
      final mac = ClientBuild(ClientPackage.dmg, arch, commit: _old);
      final release = await _catalog().check(mac, 'dev');
      expect(release.filename, 'Sena-Repo_macOS_dev-bbbbbbb_universal.dmg');
      expect(release.available, isTrue);
      expect(release.digest, _digest);
      await expectLater(_catalog().check(mac, 'beta'), throwsA(isA<UpdateFailure>()));
      await expectLater(_catalog(digest: false).check(mac, 'dev'), throwsA(isA<UpdateFailure>()));
    }
  });

  test('only chooses official published assets, by channel, architecture and packaging', () async {
    final catalog = _catalog();
    final dev = await catalog.check(device, 'dev');
    expect(dev.available, isTrue);
    expect(dev.notes, '- 测试更新');
    expect(
      dev.url.toString(),
      'https://github.com/404-GCross/Sena-Repo/releases/download/dev-release/Sena-Repo_Android_dev-bbbbbbb_universal.apk',
    );
    final beta = await catalog.check(device, 'beta');
    expect(beta.version, 'v1.0.0-beta.3');
    expect(beta.blocked, contains('Android'));
    final linux = await catalog.check(
      ClientBuild(ClientPackage.tar, 'arm64', commit: _old),
      'release',
    );
    expect(linux.filename, 'Sena-Repo_Linux_v1.2.0_arm64.tar.gz');
    for (final (kind, ending) in [
      (ClientPackage.setup, '_Setup.exe'),
      (ClientPackage.zip, '.zip'),
      (ClientPackage.image, '.AppImage'),
    ]) {
      final found = await catalog.check(ClientBuild(kind, 'amd64', commit: _old), 'beta');
      expect(found.filename, endsWith(ending));
    }
    await expectLater(
      catalog.check(ClientBuild(ClientPackage.deb, 'arm64', commit: _old), 'dev'),
      throwsA(isA<UpdateFailure>()),
    );
    await expectLater(_catalog(digest: false).check(device, 'dev'), throwsA(isA<UpdateFailure>()));
    await expectLater(
      _catalog(tagCommit: _old).check(device, 'dev'),
      throwsA(isA<UpdateFailure>()),
    );
    expect((await _catalog(status: 'diverged').check(device, 'dev')).available, isFalse);
    expect(
      (await catalog.check(
        ClientBuild(ClientPackage.apk, 'arm64', commit: _next, androidCode: 50),
        'dev',
      )).current,
      isTrue,
    );
  });

  test(
    'automatic download stops at ready until the exact target is explicitly installed',
    () async {
      final temp = await Directory.systemTemp.createTemp('client-install-');
      addTearDown(() => temp.delete(recursive: true));
      final installer = _Installer(temp, device);
      final client = ClientUpdateService(installer: installer, catalog: _catalog());
      addTearDown(client.dispose);
      final notices = <ClientNotice>[];
      client.onNotice = (kind, _) async => notices.add(kind);
      await client.configure(downloadAutomatically: true);
      await http.runWithClient(
        client.startup,
        () => MockClient((request) async {
          expect(request.url.host, 'github.com');
          expect(request.headers['authorization'], isNull);
          return http.Response('abcdef', 200);
        }),
      );
      expect(client.ready, isTrue, reason: client.error);
      expect(notices, [ClientNotice.downloaded]);
      expect(installer.installs, 0);
      final target = client.release!;
      await client.configure(newChannel: 'beta');
      await expectLater(client.install(target), throwsA(isA<UpdateFailure>()));
      expect(installer.installs, 0);
      expect(client.release!.blocked, contains('Android'));
      await client.configure(newChannel: 'dev');
      expect(client.ready, isTrue);
      await client.install(client.release!);
      expect(installer.installs, 1);
    },
  );

  test(
    'startup prompts once, never installs; ignored builds and disabled checks survive restarts',
    () async {
      final temp = await Directory.systemTemp.createTemp('client-check-');
      addTearDown(() => temp.delete(recursive: true));
      final installer = _Installer(temp, device);
      final requests = <String>[];
      final notices = <ClientNotice>[];
      ClientUpdateService create() {
        final service = ClientUpdateService(
          installer: installer,
          catalog: _catalog(paths: requests),
        );
        addTearDown(service.dispose);
        service.onNotice = (kind, _) async => notices.add(kind);
        return service;
      }

      final service = create();
      await service.startup();
      await service.startup();
      expect(notices, [ClientNotice.available]);
      await service.configure(ignore: true);
      await create().startup();
      expect(notices, [ClientNotice.available]);
      await service.configure(startupCheck: false);
      requests.clear();
      await create().startup();
      expect(requests, isEmpty);
      expect(installer.installs, 0);
    },
  );

  test(
    'verified partial resumes through a mirror; a changed download cannot be installed',
    () async {
      final root = await Directory.systemTemp.createTemp('update-download-');
      addTearDown(() => root.delete(recursive: true));
      final catalog = _catalog();
      final release = await catalog.check(device, 'dev');
      final installer = _Installer(root, device);
      final dir = await Directory('${root.path}/$_digest').create();
      final calls = <String>[];
      final transfer = UpdateTransfer(
        release,
        dir,
        client: () => MockClient((req) async {
          calls.add(req.url.host);
          expect(req.headers['authorization'], isNull);
          expect(req.headers['range'], 'bytes=3-');
          if (req.url.host == 'github.com') return http.Response('', 503);
          return http.Response('def', 206, headers: {'content-range': 'bytes 3-5/6'});
        }),
      );
      await transfer.partial.writeAsString('abc');
      await transfer.run('auto', (_, _, _) {}, (_, _, _) {}, (_) async {});
      expect(calls, ['github.com', 'gh-proxy.com']);
      expect(await transfer.package.readAsString(), 'abcdef');
      final service = ClientUpdateService(catalog: catalog, installer: installer);
      addTearDown(service.dispose);
      await service.check();
      expect(service.ready, isTrue);
      await transfer.package.writeAsString('abcdef'.toUpperCase());
      await expectLater(service.install(service.release!), throwsA(isA<UpdateFailure>()));
      expect(installer.installs, 0);
      expect(await transfer.package.exists(), isFalse);
    },
  );

  test('paused transfer resumes and rejects an incorrect range and external redirects', () async {
    final root = await Directory.systemTemp.createTemp('update-pause-');
    addTearDown(() => root.delete(recursive: true));
    final target = await _catalog().check(device, 'dev');
    final first = UpdateTransfer(
      target,
      root,
      client: () => MockClient.streaming(
        (request, _) async => http.StreamedResponse(
          Stream.fromIterable([utf8.encode('abc'), utf8.encode('def')]),
          200,
          contentLength: 6,
        ),
      ),
    );
    await first.run(
      'github',
      (bytes, _, _) {
        if (bytes == 3) first.pause();
      },
      (_, _, _) {},
      (_) async {},
    );
    expect(await first.partial.readAsString(), 'abc');
    final bad = UpdateTransfer(
      target,
      root,
      client: () => MockClient((req) async {
        expect(req.url.host, isNot('other.test'));
        if (req.url.host == 'github.com') {
          return http.Response('', 302, headers: {'location': 'https://other.test/file'});
        }
        return http.Response('def', 206, headers: {'content-range': 'bytes 0-2/6'});
      }),
    );
    await expectLater(
      bad.run('auto', (_, _, _) {}, (_, _, _) {}, (_) async {}),
      throwsA(isA<UpdateFailure>()),
    );
    expect(await first.partial.readAsString(), 'abc');
    expect(await first.package.exists(), isFalse);
  });

  Future<void> show(
    WidgetTester t,
    ClientUpdateService client, {
    ServerUpdateService? server,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
          ChangeNotifierProvider.value(value: client),
        ],
        child: MaterialApp(home: UpdateCenterScreen(server: server)),
      ),
    );
    await t.pumpAndSettle();
  }

  testWidgets('anonymous phone can select all client channels and keep a blocked one', (t) async {
    final installer = _Installer(
      Directory.systemTemp,
      ClientBuild(ClientPackage.apk, 'arm64', commit: _next, androidCode: 50),
    );
    final client = ClientUpdateService(installer: installer, catalog: _catalog());
    await show(t, client);
    expect(find.text('更新中心'), findsOneWidget);
    expect(find.text('服务端'), findsNothing);
    expect(find.text('已是最新版本'), findsOneWidget);
    await t.tap(find.text('更新通道'));
    await t.pumpAndSettle();
    expect(find.text('正式版'), findsOneWidget);
    expect(find.text('开发版 · 当前'), findsOneWidget);
    await t.tap(find.text('测试版'));
    await t.pumpAndSettle();
    await t.tap(find.text('保存并检查'));
    await t.pumpAndSettle();
    expect(client.channel, 'beta');
    expect((await SharedPreferences.getInstance()).getString('client_update_channel'), 'beta');
    expect(client.release?.version, 'v1.0.0-beta.3');
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
    client.dispose();
  });

  testWidgets(
    'authorized server tab preserves its own update channel and disappears on revocation',
    (t) async {
      final installer = _Installer(
        Directory.systemTemp,
        ClientBuild(ClientPackage.apk, 'arm64', commit: _next, androidCode: 50),
      );
      final client = ClientUpdateService(installer: installer, catalog: _catalog());
      final api = ApiClient();
      await api.connect('localhost');
      final server = ServerUpdateService(api);
      var allowed = true;
      await http.runWithClient(
        () async {
          await server.refresh(statusOnly: true);
          await show(t, client, server: server);
          await t.tap(find.text('服务端'));
          await t.pumpAndSettle();
          expect(find.text('Docker 部署'), findsOneWidget);
          expect(server.channel, 'beta');
          expect(client.channel, 'dev');
          allowed = false;
          await server.refresh(statusOnly: true);
          await t.pumpAndSettle();
          expect(find.text('服务端'), findsNothing);
          expect(find.text('已是最新版本'), findsOneWidget);
          expect(t.takeException(), isNull);
          await t.pumpWidget(const SizedBox.shrink());
        },
        () => MockClient(
          (request) async => http.Response(
            jsonEncode({'deployment': 'docker', 'version': '1.1.0-beta.1', 'channel': 'beta'}),
            allowed ? 200 : 403,
          ),
        ),
      );
      server.dispose();
      client.dispose();
    },
  );
}
