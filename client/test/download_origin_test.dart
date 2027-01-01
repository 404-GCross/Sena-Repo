import "package:flutter_secure_storage/flutter_secure_storage.dart";
import "package:flutter_test/flutter_test.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:sena_repo/services/api_client.dart";
import "package:sena_repo/services/download_origin.dart";
import "package:sena_repo/services/download_service.dart";

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await ApiClient.clearTokens();
  });
  tearDown(ApiClient.clearTokens);

  DownloadTask task({
    String? origin = "https://a.test",
    String? token = "task-token-a",
    int? userId = 1,
  }) => DownloadTask(
    gameId: 1,
    versionId: 2,
    fileName: "game.zip",
    downloadUrl: "https://cdn.test/game.zip",
    serverBaseUrl: origin,
    authToken: token,
    authUserId: userId,
    gameName: "test game",
    companyName: "test",
  );

  test("download task sends its token only to its owning server", () async {
    await ApiClient.persistSessionInfo(
      accessToken: "active-b",
      serverBaseUrl: "https://b.test",
      userId: 2,
    );
    final download = task();
    expect(download.headersForUrl("https://a.test/api/download/1/2/link"), {
      "Authorization": "Bearer task-token-a",
    });
    for (final url in [
      "https://b.test/game.zip",
      "https://cdn.test/game.zip",
      "http://a.test/file",
      "https://a.test:8443/file",
    ]) {
      expect(download.headersForUrl(url), isEmpty);
    }
  });

  test("reauthorization reuses only the same server and account", () async {
    final download = task();
    await ApiClient.persistSessionInfo(
      accessToken: "other-account-a",
      serverBaseUrl: "https://a.test",
      userId: 2,
    );
    expect(
      download.headersForUrl("https://a.test/file")["Authorization"],
      "Bearer task-token-a",
    );
    await ApiClient.persistSessionInfo(
      accessToken: "renewed-a",
      serverBaseUrl: "https://a.test",
      userId: 1,
    );
    expect(
      download.headersForUrl("https://a.test/file")["Authorization"],
      "Bearer renewed-a",
    );
  });

  test("unknown origin and unknown restored account fail closed", () async {
    await ApiClient.persistSessionInfo(
      accessToken: "active-a",
      serverBaseUrl: "https://a.test",
      userId: 1,
    );
    expect(task(origin: null).headersForUrl("https://a.test/file"), isEmpty);
    expect(
      task(token: null, userId: null).headersForUrl("https://a.test/file"),
      isEmpty,
    );
  });

  test(
    "legacy localhost bug is repaired only from a matching signed Sena URL",
    () {
      final old = <String, dynamic>{
        "gameId": 1,
        "versionId": 2,
        "serverBaseUrl": "http://localhost:11451",
        "downloadUrl":
            "https://a.test/api/download/signed/1/2?uid=7&signature=test-signature",
      };
      expect(restoredDownloadOrigin(old), "https://a.test");
      expect(restoredDownloadUserId(old), 7);
      old["downloadUrl"] = "https://cdn.test/game.zip";
      expect(restoredDownloadOrigin(old), isNull);
      expect(restoredDownloadUserId(old), isNull);
      old["downloadUrl"] =
          "https://a.test/api/download/signed/3/4?uid=7&signature=test";
      expect(restoredDownloadOrigin(old), isNull);
    },
  );

  test("new task persistence retains origin and user but not bearer token", () {
    final download = task()..extractPassword = 'fixture-password';
    final data = download.toJson();
    expect(data["authScopeVersion"], 1);
    expect(restoredDownloadOrigin(data), "https://a.test");
    expect(restoredDownloadUserId(data), 1);
    expect(data.containsKey("authToken"), isFalse);
    expect(data.containsKey('downloadUrl'), isFalse);
    expect(data.containsKey('extractPassword'), isFalse);
    expect(task().fileKey, isNot(download.fileKey));
    DownloadTask restored(String origin, int user) => DownloadTask(
      taskId: data['taskId'],
      serverBaseUrl: origin,
      authUserId: user,
      gameId: 1,
      versionId: 2,
      fileName: 'game.zip',
      downloadUrl: '',
      gameName: '',
      companyName: '',
    );
    expect(restored('https://a.test', 1).fileKey, download.fileKey);
    expect(restored('https://b.test', 1).fileKey, isNot(download.fileKey));
    expect(restored('https://a.test', 2).fileKey, isNot(download.fileKey));
    expect(data.values, isNot(contains("task-token-a")));
  });

  test(
    'signed game and patch routes use the owning HTTPS endpoint behind a proxy',
    () {
      const origin = 'https://library.test:8443';
      const game = '/api/download/signed/1218/1444';
      const patch = '/api/download/signed/steam-patch/sp_fixture';
      const query = '?expires_at=7&signature=sample%2Bvalue&proxy=1';
      String? resolve(String url, {String? key, String server = origin}) =>
          resolveDownloadUrl(
            server,
            url,
            gameId: 1218,
            versionId: 1444,
            patchLookupKey: key,
          );
      for (final host in [
        '',
        'http://backend.test:11451',
        'http://library.test',
        'https://library.test',
        origin,
      ]) {
        expect(resolve('$host$game$query'), '$origin$game$query');
        expect(
          resolve('$host$patch$query', key: 'sp_fixture'),
          '$origin$patch$query',
        );
      }
      expect(resolve('https://cdn.test/file?a=1'), 'https://cdn.test/file?a=1');
      expect(
        resolve(
          'https://library.test$game$query',
          server: 'http://library.test',
        ),
        'https://library.test$game$query',
      );
      expect(
        resolve('http://backend.test$game$query', server: 'http://[::1]:11451'),
        'http://[::1]:11451$game$query',
      );
      for (final url in [
        '',
        'http://cdn.test/file',
        '//backend.test$game$query',
        'https://user@backend.test$game$query',
        'http://backend.test$patch$query',
        'https://backend.test/api/download/signed/1218/1445$query',
        '$origin$game',
        '$origin$game?signature=',
        '$origin$game$query&signature=duplicate',
        'https://library.test$game$query#fragment',
        'ftp://backend.test$game$query',
        '/api/auth/profile/me$query',
        'http://backend.test/api/download/signed/1218/1444/other$query',
      ]) {
        expect(resolve(url), isNull);
      }
      expect(resolve('$origin$patch$query', key: 'sp_other'), isNull);
      expect(resolve('$origin$game$query', key: 'sp_fixture'), isNull);
    },
  );

  test(
    'resume identity survives signature renewal but not resource changes',
    () {
      final uri = Uri.parse('https://a.test/file?signature=old');
      final before = downloadEntityFingerprint(uri, '"one"', 8);
      expect(before, isNotNull);
      expect(
        downloadEntityFingerprint(
          uri.replace(query: 'signature=new'),
          '"one"',
          8,
        ),
        before,
      );
      expect(downloadEntityFingerprint(uri, '"two"', 8), isNot(before));
      expect(downloadEntityFingerprint(uri, '"one"', 9), isNot(before));
      expect(
        downloadEntityFingerprint(uri.replace(path: '/other'), '"one"', 8),
        isNot(before),
      );
      for (final tag in [null, '', 'W/"weak"', 'not-quoted', '"line\nbreak"']) {
        expect(downloadEntityFingerprint(uri, tag, 8), isNull);
      }
    },
  );

  test('queue migration strips secrets and never adopts unowned partials', () {
    final legacy = {
      'gameId': 1,
      'versionId': 2,
      'downloadUrl':
          'https://a.test/api/download/signed/1/2?uid=3&signature=fixture',
      'extractPassword': 'fixture-password',
      'receivedBytes': 30,
      'error': 'https://cdn.test/?signature=fixture',
    };
    final seen = <String>{};
    final migrated = DownloadTask.fromSaved(legacy, seen);
    expect(migrated.serverBaseUrl, 'https://a.test');
    expect(migrated.authUserId, 3);
    expect(migrated.downloadUrl, isEmpty);
    expect(migrated.receivedBytes, 0);
    expect(migrated.toJson().toString(), isNot(contains('fixture')));
    final saved = migrated.toJson()..['receivedBytes'] = 20;
    final restored = DownloadTask.fromSaved(saved, seen);
    expect(restored.fileKey, migrated.fileKey);
    expect(restored.receivedBytes, 20);
    final duplicate = DownloadTask.fromSaved(saved, seen);
    expect(duplicate.fileKey, isNot(restored.fileKey));
    expect(duplicate.receivedBytes, 0);
  });
}
