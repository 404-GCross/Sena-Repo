import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/services/api_client.dart';
import 'package:sena_repo/services/download_origin.dart';
import 'package:sena_repo/services/download_service.dart';
import 'package:sena_repo/services/logger_service.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.temp);
  final Directory temp;
  @override
  Future<String> getApplicationSupportPath() async => temp.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'restored OpenList tasks retain sparse data through refresh and reject stale records',
    () async {
      final temp = await Directory.systemTemp.createTemp('sena-openlist-');
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(temp);
      addTearDown(() async {
        await LoggerService().flush();
        PathProviderPlatform.instance = paths;
        await temp.delete(recursive: true);
      });
      const origin = 'https://origin.test:8443';
      const block = 16 * 1024;
      const size = block * 3 + 1;
      final control =
          (ByteData(52)
                ..setUint16(0, 1)
                ..setUint32(10, 1024 * 1024)
                ..setUint64(14, size)
                ..setUint32(30, 1)
                ..setUint32(35, 1)
                ..setUint32(43, size)
                ..setUint32(47, 1)
                ..setUint8(51, 0x50))
              .buffer
              .asUint8List();
      final data = '${'a' * block}${'b' * block}${'c' * block}d';
      final saved = <String>[];
      final partials = <int, File>{};
      final requests = <int, List<String>>{};
      final links = <int, int>{};
      final declined = <int>[];
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 7, serverBaseUrl: origin);
      for (final id in [1, 2, 3, 4, 5, 6]) {
        final task =
            DownloadTask(
                gameId: id,
                versionId: 1,
                serverBaseUrl: origin,
                authUserId: 7,
                fileName: '$id.apk',
                downloadUrl: '',
                gameName: 'fixture',
                companyName: 'test',
                sourceType: 'openlist',
                targetDir: temp.path,
                status: 'downloading',
              )
              ..entityFingerprint = downloadEntityFingerprint(
                Uri.parse('https://cdn.test/api/files/$id'),
                '"v1"',
                size,
              )
              ..receivedBytes = block + 1 + (id == 1 ? 0 : 123)
              ..totalBytes = size;
        final file = File('${temp.path}/.tmp_${task.fileKey}.apk');
        partials[id] = file;
        final prefix = id == 1 ? 0 : 123;
        await file.writeAsString(
          '${'a' * prefix}${'_' * (block - prefix)}${'b' * block}${'_' * block}d',
        );
        await File('${file.path}.aria2').writeAsBytes(id == 3 ? control.sublist(0, 36) : control);
        saved.add(
          jsonEncode({
            ...task.toJson(),
            if (id != 1) 'useDart': true,
            if (id == 2 || id == 5) ...{
              'controlDigest': id == 2 ? sha256.convert(control).toString() : '0' * 64,
              'filledThrough': prefix,
            },
          }),
        );
      }
      await (await SharedPreferences.getInstance()).setStringList('saved_tasks', saved);
      await http.runWithClient(
        () async {
          final downloads = DownloadService();
          downloads.confirmRestart = (task, _) async {
            declined.add(task.gameId);
            return false;
          };
          await downloads.tasks
              .firstWhere(
                (tasks) =>
                    tasks.length == saved.length && tasks.every((task) => !task.state.active),
              )
              .timeout(const Duration(seconds: 15));
          for (final task in downloads.currentTasks) {
            final id = task.gameId;
            final file = partials[id]!;
            final checkpoint = File('${file.path}.aria2');
            if (id <= 2) {
              expect(task.state, DownloadStatus.done, reason: task.error);
              expect(await File(task.outputPath!).readAsString(), data);
              expect(await checkpoint.exists(), isFalse);
            } else if (id == 6) {
              expect(task.state, DownloadStatus.failed);
              expect(task.error, contains('403'));
              expect(task.refreshCount, 3); // Restored link plus two refreshes.
              expect(await file.readAsString(), startsWith('a' * block));
              expect(await checkpoint.exists(), isTrue);
              expect(task.outputPath, isNull);
            } else {
              expect(task.state, DownloadStatus.paused, reason: task.error);
              expect(task.outputPath, isNull);
              expect(await file.readAsString(), contains('_' * block));
              expect(await checkpoint.exists(), isTrue);
              expect(requests[id], ['bytes=0-0']);
            }
          }
        },
        () => MockClient((req) async {
          if (req.url.origin == origin) {
            expect(req.headers['authorization'], 'Bearer fixture');
            if (!req.url.path.endsWith('/link')) return http.Response('{"versions":[]}', 200);
            final id = int.parse(req.url.pathSegments[2]);
            final n = links[id] = (links[id] ?? 0) + 1;
            return http.Response(jsonEncode({'url': 'https://cdn.test/api/files/$id?v=$n'}), 200);
          }
          expect(req.headers['authorization'], isNull);
          final id = int.parse(req.url.pathSegments.last);
          final range = req.headers['range']!;
          requests.putIfAbsent(id, () => []).add(range);
          if (range != 'bytes=0-0') expect(req.headers['if-match'], '"v1"');
          if (id == 1 && range == 'bytes=32768-49151' && req.url.query == 'v=1') {
            return http.Response('', 403);
          }
          if (id == 6 &&
              range != 'bytes=0-0' &&
              (req.url.query == 'v=1' || range == 'bytes=32768-49151')) {
            return http.Response('', 403);
          }
          final bounds = range.substring(6).split('-').map(int.parse).toList();
          return http.Response(
            data.substring(bounds.first, bounds.last + 1),
            206,
            headers: {
              'etag': id == 4 ? '"v2"' : '"v1"',
              'content-range': 'bytes ${bounds.first}-${bounds.last}/$size',
            },
          );
        }),
      );
      expect(declined, unorderedEquals([3, 4, 5]));
      expect(links[1], 2);
      expect(links[6], 3);
      expect(requests[1], [
        'bytes=0-0',
        'bytes=0-16383',
        'bytes=32768-49151',
        'bytes=0-0',
        'bytes=32768-49151',
      ]);
      expect(requests[2], ['bytes=0-0', 'bytes=123-16383', 'bytes=32768-49151']);
    },
  );
}
