import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/models/patch_progress.dart';
import 'package:sena_repo/services/agent_service.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/download_tool_policy.dart';
import 'package:sena_repo/services/logger_service.dart';
import 'package:sena_repo/services/steam_service.dart';
import 'package:sena_repo/widgets/patch_progress_bar.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.dir);
  final String dir;
  @override
  Future<String> getApplicationSupportPath() async => dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('aria2 progress reads complete byte counters across console chunks', () {
    final reader = Aria2ProgressReader();
    expect(reader.add('[#3bad71 1179648B/41943'.codeUnits), isNull);
    expect(reader.add('04B(28%) CN:1 DL:1196397B ETA:2s]\r'.codeUnits), (
      received: 1179648,
      total: 4194304,
      speed: 1196397,
    ));
    expect(reader.connections, 1);
    expect(reader.add('FILE: fixture.zip\n'.codeUnits), isNull);
    expect(reader.add('[#abcd12 1024B/0B CN:1 DL:512B]'.codeUnits), (
      received: 1024,
      total: 0,
      speed: 512,
    ));
  });

  testWidgets(
    'the shared bar keeps bytes and speed during download, not during analysis',
    (tester) async {
      Future<void> render(PatchProgress p) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 300, child: PatchProgressBar(p)),
          ),
        ),
      );
      double? value() => tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value;
      await render(
        const PatchProgress(
          PatchStage.downloading,
          received: 99,
          total: 100,
          speed: 2048,
        ),
      );
      expect(value(), .99);
      expect(find.text('下载补丁 99%'), findsOneWidget);
      expect(find.text('99 B / 100 B'), findsOneWidget);
      expect(find.text('2.0 KB/s'), findsOneWidget);
      await render(const PatchProgress(PatchStage.downloading, received: 123));
      expect(value(), isNull);
      expect(find.text('已下载 123 B'), findsOneWidget);
      await render(PatchProgress.analysis(local: false));
      expect(value(), isNull);
      expect(find.textContaining('已等待'), findsOneWidget);
      expect(find.textContaining('/s'), findsNothing);
      expect(find.textContaining('%'), findsNothing);
      await render(
        const PatchProgress(PatchStage.extracting, extractedFraction: .5),
      );
      expect(value(), .5);
      expect(find.text('解压补丁 50%'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'smart patch uses real transfer updates, reuses verified cache, and skips transfer for local patches',
    () async {
      final dir = await Directory.systemTemp.createTemp('sena-smart-progress-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(dir.path);
      addTearDown(() async {
        await LoggerService().flush();
        PathProviderPlatform.instance = previous;
        await dir.delete(recursive: true);
      });
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({
        'local_download_dir': '${dir.path}/downloads',
      });
      final game = await Directory('${dir.path}/game').create();
      final source = await File(
        '${game.path}/data.bin',
      ).writeAsBytes(List.generate(65536, (i) => i % 251));
      final binary = Platform.isWindows
          ? 'Windows-x64/7zz.exe'
          : Abi.current() == Abi.linuxArm64
          ? 'Linux-arm64/7zz'
          : 'Linux-x64/7zz';
      final executable = await File(
        'assets/binaries/7zip-zstd/$binary',
      ).copy('${dir.path}/${Platform.isWindows ? '7z.exe' : '7zz'}');
      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', executable.path]);
      }
      final archive = File('${dir.path}/patch.zip');
      final made = await Process.run(executable.path, [
        'a',
        '-tzip',
        '-mx0',
        archive.path,
        'data.bin',
      ], workingDirectory: game.path);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      final bytes = await archive.readAsBytes();
      final api = ApiClient();
      await api.connect('origin.test', useHttps: true, port: 443);
      await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 7, serverBaseUrl: api.baseUrl);
      final agent = AgentService(api);
      final updates = <PatchProgress>[];
      final requests = <String>[];
      var retryProbe = true;
      String? verifiedDigest;
      PatchMatch match(String source) => PatchMatch(
        appId: '42',
        gameName: 'Game',
        installDir: 'game',
        patchAvailable: true,
        patchLookupKey: 'sp_fixture',
        patchFilename: 'patch.zip',
        sourceType: source,
      );

      await http.runWithClient(
        () async {
          Future<void> run(String source) async {
            updates.clear();
            requests.clear();
            final result = await SteamService.configureLocalPatch(
              agent,
              match(source),
              game.path,
              updates.add,
            );
            expect(result['status'], 'confirmed');
          }

          await run('openlist');
          await LoggerService().flush();
          final failedProbes = <Map>[];
          await for (final file in Directory(
            '${dir.path}/logs',
          ).list(recursive: true)) {
            if (file is! File || !file.path.endsWith('.jsonl')) continue;
            for (final line in await file.readAsLines()) {
              final record = jsonDecode(line) as Map;
              if (record['event'] == 'download.response' &&
                  record['level'] == 'WARN') {
                failedProbes.add(record);
              }
            }
          }
          expect(failedProbes.single['fields']['hops'], [
            'https://cdn.test HTTP 302',
            'https://storage.test HTTP 502',
          ]);
          expect(failedProbes.single['task_id'], isNotEmpty);
          expect(
            jsonEncode(failedProbes),
            isNot(contains('private-signature')),
          );
          expect(
            updates.map((p) => p.stage),
            containsAllInOrder([
              PatchStage.readingGame,
              PatchStage.requestingLink,
              PatchStage.downloading,
              PatchStage.readingArchive,
              PatchStage.hashing,
              PatchStage.analyzing,
            ]),
          );
          expect(
            updates.any(
              (p) =>
                  p.downloading &&
                  p.total == bytes.length &&
                  p.received > 0 &&
                  p.received < p.total,
            ),
            isTrue,
          );
          expect(updates.last.stage, PatchStage.analyzing);
          await run('openlist');
          expect(
            updates.map((p) => p.stage),
            containsAllInOrder([
              PatchStage.checkingCache,
              PatchStage.readingCachedArchive,
              PatchStage.analyzing,
            ]),
          );
          expect(updates.any((p) => p.downloading), isFalse);
          expect(requests, isNot(contains('/api/fixture')));
          await run('local');
          expect(updates.map((p) => p.stage).toSet(), {
            PatchStage.readingGame,
            PatchStage.analyzingLocal,
          });
          expect(updates.any((p) => p.entries == 1), isTrue);
          expect(requests, ['/api/agent/patches/sp_fixture/configure']);
          updates.clear();
          requests.clear();
          await source.writeAsString('before injection');
          final injection = await SteamService.injectPatch(
            appId: '42',
            patchLookupKey: 'sp_fixture',
            patchFilename: 'patch.zip',
            serverBaseUrl: agent.origin,
            downloadUrl: 'https://cdn.test/api/fixture',
            sourceType: 'openlist',
            installDir: game.path,
            expectedSha256: verifiedDigest!,
            onProgress: updates.add,
          );
          expect(injection['stage'], 'done', reason: '${injection['error']}');
          expect(
            updates.map((p) => p.stage),
            containsAllInOrder([
              PatchStage.checkingCache,
              PatchStage.readingCachedArchive,
              PatchStage.extracting,
              PatchStage.installing,
            ]),
          );
          expect(requests, isEmpty);
          expect(await source.length(), 65536);
        },
        () => MockClient.streaming((request, body) async {
          requests.add(request.url.path);
          final payload = await body.bytesToString();
          http.StreamedResponse jsonReply(Map value) => http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode(value))),
            200,
          );
          if (request.url.path.endsWith('/link')) {
            return jsonReply({'url': 'https://cdn.test/api/fixture'});
          }
          if (request.url.path.endsWith('/configure')) {
            final data = jsonDecode(payload);
            expect(data['game_files'], ['data.bin']);
            if (updates.last.stage == PatchStage.analyzing) {
              expect(data['archive_files'], ['data.bin']);
              expect(data['sha256'], matches(RegExp(r'^[a-f0-9]{64}$')));
              verifiedDigest = data['sha256'] as String;
            }
            return jsonReply({'status': 'confirmed'});
          }
          if (request.url.host == 'storage.test') {
            return http.StreamedResponse(
              const Stream.empty(),
              502,
              headers: {'retry-after': '1'},
            );
          }
          expect(request.url.path, '/api/fixture');
          if (request.headers['range'] != null) {
            if (retryProbe) {
              retryProbe = false;
              return http.StreamedResponse(
                const Stream.empty(),
                302,
                headers: {
                  'location':
                      'https://storage.test/private-signature?sign=private-signature',
                },
              );
            }
            return http.StreamedResponse(
              Stream.value([bytes.first]),
              206,
              headers: {'content-range': 'bytes 0-0/${bytes.length}'},
              contentLength: 1,
            );
          }
          Stream<List<int>> chunks() async* {
            yield bytes.sublist(0, 4096);
            await Future<void>.delayed(const Duration(milliseconds: 20));
            yield bytes.sublist(4096);
          }

          return http.StreamedResponse(
            chunks(),
            200,
            contentLength: bytes.length,
          );
        }),
      );
    },
    skip: !Platform.isLinux && !Platform.isWindows,
  );
}
