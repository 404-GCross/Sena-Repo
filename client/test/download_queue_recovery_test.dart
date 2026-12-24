import 'dart:convert';
import 'dart:io';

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
  _Paths(this.root);
  final String root;
  @override
  Future<String> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'restored downloads reacquire links and only append a verified prefix',
    () async {
      final temp = await Directory.systemTemp.createTemp('sena-queue-');
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(temp.path);
      addTearDown(() async {
        await LoggerService().flush();
        PathProviderPlatform.instance = paths;
        await temp.delete(recursive: true);
      });
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      await ApiClient.persistSessionInfo(
        accessToken: 'fixture',
        userId: 7,
        serverBaseUrl: 'https://origin.test',
      );
      final prefs = await SharedPreferences.getInstance();
      final saved = <String>[];
      final requests = <String>[];
      for (final id in [1, 2]) {
        final uri = Uri.parse('https://cdn.test/api/files/$id');
        final task =
            DownloadTask(
                gameId: id,
                versionId: 1,
                serverBaseUrl: 'https://origin.test',
                authUserId: 7,
                fileName: '$id.apk',
                downloadUrl: '',
                gameName: 'fixture',
                companyName: 'test',
                targetDir: temp.path,
                installRelative: id == 2 ? 'source/company/2.apk' : null,
              )
              ..streamPrefix = true
              ..receivedBytes = 3
              ..totalBytes = 6
              ..entityFingerprint = downloadEntityFingerprint(
                uri,
                '"original"',
                6,
              );
        await File(
          '${temp.path}/.tmp_${task.fileKey}.apk',
        ).writeAsString('old');
        saved.add(jsonEncode(task.toJson()));
      }
      await prefs.setStringList('saved_tasks', saved);
      await http.runWithClient(
        () async {
          final downloads = DownloadService();
          await downloads.tasks
              .firstWhere(
                (tasks) =>
                    tasks.length == 2 &&
                    tasks.every((t) => ['failed', 'done'].contains(t.status)),
              )
              .timeout(const Duration(seconds: 15));
          for (final task in downloads.currentTasks) {
            expect(task.status, 'done', reason: task.error);
            final components = task.gameId == 1
                ? ['test', '1.apk']
                : ['source', 'company', '2.apk'];
            expect(
              task.outputPath,
              [temp.path, ...components].join(Platform.pathSeparator),
            );
            expect(
              await File(task.outputPath!).readAsString(),
              task.gameId == 1 ? 'oldend' : 'newend',
            );
          }
        },
        () => MockClient((req) async {
          final path = req.url.path;
          if (req.url.host == 'origin.test') {
            expect(req.headers['authorization'], 'Bearer fixture');
            if (path.endsWith('/link')) {
              final id = req.url.pathSegments[2];
              requests.add('link:$id');
              return http.Response(
                jsonEncode({'url': 'https://cdn.test/api/files/$id'}),
                200,
              );
            }
            return http.Response('{"versions":[]}', 200);
          }
          expect(req.headers['authorization'], isNull);
          final id = req.url.pathSegments.last;
          final tag = id == '1' ? '"original"' : '"replacement"';
          final range = req.headers['range'];
          requests.add('$id:$range');
          if (range == 'bytes=0-0') {
            return http.Response(
              'x',
              206,
              headers: {'etag': tag, 'content-range': 'bytes 0-0/6'},
            );
          }
          expect(req.headers['if-match'], tag);
          if (range == 'bytes=3-') {
            return http.Response(
              'end',
              206,
              headers: {'etag': tag, 'content-range': 'bytes 3-5/6'},
            );
          }
          return http.Response('newend', 200, headers: {'etag': tag});
        }),
      );
      expect(
        requests,
        containsAll(['link:1', 'link:2', '1:bytes=3-', '2:null']),
      );
      expect(requests, isNot(contains('2:bytes=3-')));
    },
  );
}
