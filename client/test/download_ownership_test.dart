import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/api_response_utils.dart';
import 'package:sena_repo/services/download_service.dart';
import 'package:sena_repo/services/logger_service.dart';
import 'package:sena_repo/services/shortcut_service.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final original = PathProviderPlatform.instance;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('sena-tasks-');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDownAll(() async {
    await LoggerService().flush();
    PathProviderPlatform.instance = original;
    await root.delete(recursive: true);
  });

  test('cancel affects only owned children, including a late Process.start', () async {
    DownloadTask task(int id) => DownloadTask(
      gameId: id,
      versionId: id,
      fileName: 'game.zip',
      downloadUrl: '',
      gameName: 'fixture',
      companyName: '',
      status: 'extracting',
    );
    final a = task(1);
    final b = task(2);
    final first = await Process.start('cat', []);
    final second = await Process.start('cat', []);
    addTearDown(() {
      first.kill();
      second.kill();
    });
    a.processes.attach(first, stopped: false);
    b.processes.attach(second, stopped: false);
    final late = Process.start('cat', []);
    DownloadService().cancelTask(a);
    final child = await late;
    addTearDown(() {
      child.kill();
    });
    a.processes.attach(child, stopped: a.state == DownloadStatus.cancelled);
    await Future.wait([child.exitCode, first.exitCode]).timeout(const Duration(seconds: 5));
    second.stdin.writeln('still running');
    await second.stdin.close();
    expect(await utf8.decodeStream(second.stdout), 'still running\n');
    expect(await second.exitCode, 0);
  }, skip: Platform.isWindows);

  test(
    'paused patches retain verified bytes, invalidate changed entities and clean up on cancel',
    () async {
      final service = DownloadService();
      await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 7, serverBaseUrl: 'https://origin.test');
      service.confirmRestart = (_, reason) async => reason.contains('版本');
      final directory = Directory(await service.downloadDir);
      final ranges = <String?>[];
      var tag = '"one"';
      Future<void> pauseAfterChunk({String target = 'game', int prefix = 0}) async {
        final result = await service.downloadPatch(
          appId: '100',
          serverBaseUrl: 'https://origin.test',
          installDir: root.path,
          targetDir: target,
          patchFilename: 'patch.zip',
          downloadUrl: 'https://cdn.test/api/patch/100?nonce=${ranges.length}',
          onProgress: (progress) {
            if (progress.received > prefix) service.pausePatchInjection('100');
          },
        );
        expect(result.$1, '已暂停');
      }

      await http.runWithClient(
        () async {
          await pauseAfterChunk();
          final file = (await directory.list().single) as File;
          expect(await file.readAsString(), 'abc');
          await pauseAfterChunk(prefix: 3);
          expect(await file.readAsString(), 'abcabc');
          tag = '"two"';
          await pauseAfterChunk();
          expect(await file.readAsString(), 'abc');
          await pauseAfterChunk(target: 'another');
          expect(await file.exists(), isFalse);
          expect(ranges, [null, 'bytes=3-', null, null]);
          service.cancelPatchInjection('100');
          await pumpEventQueue();
          expect(await directory.list().toList(), isEmpty);
        },
        () => MockClient.streaming((request, body) async {
          final range = request.headers['range'];
          if (range == 'bytes=0-0') {
            return http.StreamedResponse(
              Stream.value([1]),
              206,
              headers: {'etag': tag, 'content-range': 'bytes 0-0/9'},
            );
          }
          ranges.add(range);
          expect(request.headers['if-match'], tag);
          Stream<List<int>> data() async* {
            yield utf8.encode('abc');
            await pumpEventQueue();
          }

          return http.StreamedResponse(
            data(),
            range == null ? 200 : 206,
            contentLength: range == null ? 9 : 6,
            headers: {'etag': tag, if (range != null) 'content-range': 'bytes 3-8/9'},
          );
        }),
      );
    },
  );

  test(
    'executable candidates prefer a matching game folder and then root files by size',
    () async {
      final folder = await root.createTemp('executables-');
      final nested = await Directory('${folder.path}/game/bin').create(recursive: true);
      Future<String> make(String name, int size) async =>
          (await File('${folder.path}/$name').writeAsBytes(List.filled(size, 1))).path;
      await make('another.exe', 500);
      await make('game/readme.sh', 500);
      final big = await make('game/main.EXE', 100);
      final small = await make('game/setup.exe', 10);
      final other = await make('game/bin/other.exe', 200);
      expect(await ShortcutService.findAllExecutables(folder.path, gameName: 'game'), [
        big,
        small,
        other,
      ]);
      expect(await nested.exists(), isTrue);
    },
    skip: !Platform.isWindows && !Platform.isLinux,
  );

  test(
    'failed searches, merges and moves preserve server rejections without retrying writes',
    () async {
      final requests = <String>[];
      await http.runWithClient(
        () async {
          final api = ApiClient();
          for (final action in [
            () => api.searchGameTargets('a & b'),
            () => api.transferGame(2, 3),
            () => api.transferGame(2, 3, versionId: 7),
          ]) {
            await expectLater(
              action(),
              throwsA(isA<ApiResponseException>().having((e) => e.message, 'message', 'rejected')),
            );
          }
        },
        () => MockClient((request) async {
          requests.add('${request.method} ${request.url.path}');
          if (request.method == 'GET') expect(request.url.queryParameters['q'], 'a & b');
          if (request.url.path.endsWith('/move')) {
            expect(request.url.queryParameters['to_game_id'], '3');
          }
          return http.Response('{"detail":"rejected"}', [400, 409, 404][requests.length - 1]);
        }),
      );
      expect(requests, [
        'GET /api/games/search',
        'POST /api/games/2/merge/3',
        'POST /api/games/2/versions/7/move',
      ]);
    },
  );
}
