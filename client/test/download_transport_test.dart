import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/services/api_client.dart';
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
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final paths = PathProviderPlatform.instance;
  final overrides = HttpOverrides.current;
  const mib = 1024 * 1024;
  final block = Uint8List.fromList(List.generate(65536, (i) => i % 251));
  late Directory root;
  late DownloadService service;
  late HttpServer server;
  late String origin;
  final sizes = <int, int>{};
  final transferred = <int, int>{};
  final ranges = <int, List<String?>>{};
  final links = <int, int>{};
  final versions = <int, String>{};
  final faults = <int, int>{};
  var active = 0;
  var peak = 0;
  final dropped = <int>{};
  final signedRequests = <String>[];
  final interruptedSegments = <int, int>{};
  final recoveredSegments = <(int, int)>[];

  String internalLink(String revision) =>
      'http://internal.invalid:11451/api/download/signed/12/1?signature=$revision';

  Future<void> serve(HttpRequest request) async {
    final route = request.uri.pathSegments;
    final response = request.response;
    if (request.method == 'POST') {
      final id = int.parse(route[2]);
      links[id] = (links[id] ?? 0) + 1;
      final prefix = id == 11 || id == 17 ? 'file' : 'api/files';
      final url = switch (id) {
        12 => internalLink('renewed'),
        13 => internalLink('mismatched'),
        _ => '$origin/$prefix/$id?fresh=1',
      };
      response.write(jsonEncode({'url': url}));
      await response.close();
      return;
    }
    if (request.uri.path == '/api/download/signed/12/1') {
      final revision = request.uri.queryParameters['signature']!;
      signedRequests.add(revision);
      await response.redirect(Uri.parse('$origin/api/files/12?revision=$revision'), status: 302);
      return;
    }
    final id = int.parse(route.last);
    final size = sizes[id]!;
    final tag = versions[id] ?? '"v1"';
    final range = request.headers.value('range');
    final probe = range == 'bytes=0-0';
    ranges.putIfAbsent(id, () => []).add(request.method == 'HEAD' ? 'HEAD' : range);
    final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
    final start = int.tryParse(match?[1] ?? '') ?? 0;
    final end = int.tryParse(match?[2] ?? '') ?? size - 1;
    if (id == 14 && request.method == 'HEAD') {
      response.statusCode = 503;
      await response.close();
      return;
    }
    if (!probe && faults.containsKey(id)) {
      response.statusCode = faults.remove(id)!;
      response.headers.set('Retry-After', '1');
      await response.close();
      return;
    }
    if (id != 7) {
      response.headers.set('etag', tag);
      response.headers.set('x-sena-download-head', '1');
      if (!probe && request.headers.value('if-match') != tag) {
        response.statusCode = 412;
        await response.close();
        return;
      }
    }
    final partial = match != null && id != 7;
    if (partial) {
      response.statusCode = 206;
      response.headers.set('content-range', 'bytes $start-$end/$size');
      response.headers.set('accept-ranges', 'bytes');
    }
    final stop = partial ? end + 1 : size;
    response.contentLength = stop - start;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    if (id == 14 && !probe) {
      if (range == null || stop - start > 8 * mib) {
        final socket = await response.detachSocket();
        final bytes = 24 * block.length;
        interruptedSegments[start] = bytes;
        for (var n = 0; n < 24; n++) {
          socket.add(block);
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 4));
        }
        await socket.close();
        return;
      }
      recoveredSegments.add((start, stop));
    }
    if (id == 15 && !probe && dropped.add(id)) {
      final socket = await response.detachSocket();
      socket.add(block);
      await socket.flush();
      await socket.close();
      return;
    }
    if ({9, 11, 12, 17}.contains(id) && !probe && dropped.add(id)) {
      final socket = await response.detachSocket();
      final chunks = id == 12 ? 1 : (size * .8 / block.length).ceil();
      for (var i = 0; i < chunks; i++) {
        socket.add(block);
      }
      transferred[id] = chunks * block.length;
      if (id != 9) faults[id] = 403;
      await socket.flush();
      await socket.close();
      return;
    }
    final paced = !probe && (id == 1 || id == 2 || id == 8 || id == 16 && range == null);
    Socket? socket;
    var disconnected = false;
    if (paced) {
      // HttpResponse suppresses socket errors and can accept writes after a pause.
      response.persistentConnection = false;
      socket = await response.detachSocket();
      socket.listen(
        null,
        onDone: () => disconnected = true,
        onError: (Object _) => disconnected = true,
      );
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) => disconnected = true));
    }
    final IOSink output = socket ?? response;
    if (!probe) {
      active++;
      if (active > peak) peak = active;
    }
    try {
      for (var i = start; i < stop && !disconnected;) {
        final offset = i % block.length;
        final n = (stop - i).clamp(1, block.length - offset);
        output.add(Uint8List.sublistView(block, offset, offset + n));
        await output.flush();
        if (disconnected) break;
        if (!probe) transferred[id] = (transferred[id] ?? 0) + n;
        i += n;
        if (paced) {
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
      }
      await output.close();
    } on IOException {
      // A pause deliberately closes sockets while the fixture is writing.
    } finally {
      socket?.destroy();
      if (!probe) active--;
    }
  }

  setUpAll(() async {
    HttpOverrides.global = null;
    root = await Directory.systemTemp.createTemp('sena-real-transfer-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(serve);
    origin = 'http://127.0.0.1:${server.port}';
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 1, serverBaseUrl: origin);
    messenger.setMockMessageHandler('flutter/assets', (message) async {
      final path = utf8.decode(
        message!.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes),
      );
      if (!path.endsWith('/aria2c')) return null;
      final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'x64';
      return ByteData.sublistView(
        await File('assets/binaries/aria2/linux-$arch/aria2c').readAsBytes(),
      );
    });
    service = DownloadService();
    await service.ready;
  });

  tearDownAll(() async {
    await server.close(force: true);
    await LoggerService().flush();
    messenger.setMockMessageHandler('flutter/assets', null);
    PathProviderPlatform.instance = paths;
    HttpOverrides.global = overrides;
    await root.delete(recursive: true);
  });

  DownloadTask start(int id, int size, {bool aria = false, String? digest}) {
    sizes[id] = size;
    return service.startDownload(
      serverBaseUrl: origin,
      authUserId: 1,
      authToken: null,
      gameId: id,
      versionId: 1,
      fileName: '$id.apk',
      gameName: 'fixture',
      companyName: 'test',
      expectedBytes: size,
      expectedSha256: digest,
      sourceType: {12, 14, 15, 16, 17}.contains(id) ? 'openlist' : 'local',
      downloadUrl: id == 12
          ? internalLink('initial')
          : '$origin/${aria ? 'file' : 'api/files'}/$id',
    );
  }

  Future<void> waitFor(DownloadTask t, bool Function() condition) async {
    if (!condition()) {
      await service.tasks
          .firstWhere((_) => condition() || t.state == DownloadStatus.failed)
          .timeout(
            const Duration(seconds: 25),
            onTimeout: () =>
                throw StateError('${t.status}: ${t.error ?? t.activity} ${t.receivedBytes}'),
          );
    }
    expect(condition(), isTrue, reason: '${t.status}: ${t.error} ${ranges[t.gameId]}');
  }

  Future<List<Map>> taskLogs(DownloadTask task) async {
    await LoggerService().flush();
    final entries = <Map>[];
    await for (final file in Directory('${root.path}/logs').list(recursive: true)) {
      if (file is File && file.path.endsWith('.jsonl')) {
        final rows = (await file.readAsLines()).map(jsonDecode).whereType<Map>();
        entries.addAll(rows.where((e) => e['task_id'] == task.taskId));
      }
    }
    return entries;
  }

  test(
    'bundled aria2 uses parallel ranges and resumes its own sparse file after pause',
    () async {
      const size = 48 * mib;
      final digest =
          (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
              .toString();
      final t = start(1, size, aria: true, digest: digest);
      await waitFor(
        t,
        () => t.receivedBytes >= 4 * mib && t.connections == 2 || t.state == DownloadStatus.done,
      );
      expect(t.engine, 'Aria2');
      expect(t.connections, 2);
      expect(peak, greaterThanOrEqualTo(2));
      expect(ranges[1]!.where((r) => r == 'bytes=0-0'), hasLength(1));
      service.pauseTask(t);
      final control = File('${root.path}/.tmp_${t.fileKey}.apk.aria2');
      expect(await control.exists(), isTrue);
      final before = ranges[1]!.length;
      service.resumeTask(t);
      await waitFor(t, () => t.state == DownloadStatus.done);
      expect(t.digestVerified, isTrue);
      expect(await control.exists(), isFalse);
      final stopped = (await taskLogs(
        t,
      )).singleWhere((e) => e['event'] == 'download.aria2_stopped');
      expect(stopped['fields']['reason'], 'paused');
      final resumed = ranges[1]!
          .skip(before)
          .where((range) => range != 'HEAD' && range != 'bytes=0-0');
      expect(resumed, isNotEmpty);
      expect(resumed, everyElement(matches(r'^bytes=[1-9]\d*-')), reason: '${ranges[1]}');
      expect(transferred[1], lessThan(size + 8 * mib), reason: '${ranges[1]}');
    },
    skip: !Platform.isLinux,
  );

  test('Dart resumes noncontiguous parts without fetching completed ranges', () async {
    final t = start(2, 32 * mib);
    await waitFor(t, () => t.receivedBytes > 4 * mib);
    service.pauseTask(t);
    final before = ranges[2]!.length;
    service.resumeTask(t);
    await waitFor(t, () => t.state == DownloadStatus.done);
    final resumed = ranges[2]!.skip(before).toList();
    expect(resumed, contains('bytes=0-0'));
    expect(resumed, isNot(contains('bytes=0-8388607')));
    expect(resumed, isNot(contains('bytes=8388608-16777215')));
    expect(transferred[2], lessThan(34 * mib));
  });

  test('three active transfers share one rate and can release it', () async {
    await service.setDownloadSpeedLimitKbps(1536);
    final watch = Stopwatch()..start();
    try {
      final batch = [for (var id = 3; id <= 5; id++) start(id, mib, aria: true)];
      await Future.wait([for (final t in batch) waitFor(t, () => t.state == DownloadStatus.done)]);
      expect(watch.elapsedMilliseconds, inInclusiveRange(1800, 6000));
    } finally {
      await service.setDownloadSpeedLimitKbps(0);
    }
  });

  test('expired link refreshes once and a wrong digest prevents publication', () async {
    faults[6] = 403;
    final t = start(6, mib, digest: '0' * 64);
    await waitFor(t, () => t.state == DownloadStatus.failed);
    expect(t.error, contains('SHA-256'));
    expect(links[6], 1);
    expect(t.outputPath, isNull);
  });

  test('ignored Range without a validator uses a single stream and retries 429', () async {
    faults[7] = 429;
    final time = Stopwatch()..start();
    final t = start(7, mib, aria: true);
    await waitFor(t, () => t.state == DownloadStatus.done);
    expect(time.elapsedMilliseconds, greaterThanOrEqualTo(1000));
    expect(t.supportsResume, isFalse);
    expect(t.retryCount, 1);
    expect(ranges[7], ['bytes=0-0', null, 'bytes=0-0', null]);
  });

  test('declining a restart preserves a replaced file breakpoint', () async {
    final t = start(8, 8 * mib);
    await waitFor(t, () => t.receivedBytes > mib);
    service.pauseTask(t);
    versions[8] = '"v2"';
    var asked = false;
    service.confirmRestart = (_, reason) async {
      asked = true;
      return false;
    };
    service.resumeTask(t);
    await waitFor(t, () => asked && t.state == DownloadStatus.paused);
    expect(await File('${root.path}/.tmp_${t.fileKey}.apk').length(), greaterThan(mib));
    expect(t.outputPath, isNull);
    service.cancelTask(t);
  });

  test('a dropped connection at 80% resumes from the actual persisted offset', () async {
    const size = 8 * mib;
    final digest =
        (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
            .toString();
    final task = start(9, size, digest: digest);
    await waitFor(task, () => task.state == DownloadStatus.done);
    expect(task.digestVerified, isTrue);
    expect(task.retryCount, 1);
    expect(ranges[9]!.last, startsWith('bytes='));
    expect(transferred[9], size);
  });

  test('OpenList drop at 5% followed by 403 resumes through the original proxy endpoint', () async {
    final size = block.length * 20;
    final digest = (await sha256.bind(Stream.fromIterable(List.filled(20, block))).first)
        .toString();
    await service.setDownloadSpeedLimitKbps(4096);
    try {
      final task = start(12, size, digest: digest);
      await waitFor(task, () => task.state == DownloadStatus.done);
      expect(task.digestVerified, isTrue);
      expect(signedRequests, ['initial', 'initial', 'renewed']);
      expect(links[12], 1);
      expect(ranges[12]!.last, 'bytes=${block.length}-');
      expect(transferred[12], size);
    } finally {
      await service.setDownloadSpeedLimitKbps(0);
    }
  });

  test('a wrong signed route is rejected without retrying it as a gateway failure', () async {
    faults[13] = 403;
    final task = start(13, mib);
    await waitFor(task, () => task.state == DownloadStatus.failed);
    expect(task.error, contains('无效下载链接'));
    expect(task.error, isNot(contains('502')));
    expect(task.retryCount, 0);
    expect(links[13], 1);
    expect(task.outputPath, isNull);
  });

  test(
    'Dart fills real aria2 OpenList holes without requesting completed ranges again',
    () async {
      const size = 128 * mib;
      final digest =
          (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
              .toString();
      var asked = false;
      service.confirmRestart = (_, _) async {
        asked = true;
        return false;
      };
      final task = start(14, size, aria: true, digest: digest);
      await waitFor(
        task,
        () => task.state == DownloadStatus.done || task.state == DownloadStatus.paused,
      );
      expect(asked, isFalse);
      expect(task.digestVerified, isTrue);
      expect(task.engine, 'Dart 单连接');
      expect(interruptedSegments, hasLength(2));
      expect(interruptedSegments, contains(0));
      expect(recoveredSegments, isNotEmpty);
      for (final (start, end) in recoveredSegments) {
        for (final retained in interruptedSegments.keys) {
          expect(
            end <= retained || start >= retained + mib,
            isTrue,
            reason: 'repeated a complete piece at $retained: $start-$end',
          );
        }
      }
      expect(ranges[14], contains('HEAD'));
      expect(ranges[14]!.where((range) => range == 'bytes=0-0'), hasLength(3));
      expect(await File('${root.path}/.tmp_${task.fileKey}.apk.aria2').exists(), isFalse);
      final entries = await taskLogs(task);
      final native = entries.where((e) => e['event'] == 'download.aria2');
      expect(native.map((e) => e['fields']['split']), [2, 1]);
      final handoff = entries.singleWhere((e) => e['event'] == 'download.aria2_handoff');
      expect(handoff['fields']['retained'], size - transferred[14]!);
    },
    skip: !Platform.isLinux,
  );

  test(
    'OpenList takes over exit 7 from a stopped aria2 child without a retry or another probe',
    () async {
      const size = 32 * mib;
      final digest =
          (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
              .toString();
      final task = start(16, size, aria: true, digest: digest);
      await waitFor(task, () => task.receivedBytes >= mib || task.state == DownloadStatus.done);
      expect(task.engine, 'Aria2');
      task.processes.stop();
      await waitFor(
        task,
        () => task.state == DownloadStatus.done || task.state == DownloadStatus.paused,
      );
      expect(task.state, DownloadStatus.done, reason: task.error);
      expect(task.engine, 'Dart 单连接');
      expect(task.retryCount, 0);
      expect(task.refreshCount, 0);
      expect(task.digestVerified, isTrue);
      expect(ranges[16]!.where((r) => r == 'bytes=0-0'), hasLength(1));
      final entries = await taskLogs(task);
      final failure = entries.singleWhere((e) => e['event'] == 'download.aria2_failed');
      expect(failure['fields']['exit'], 7);
      expect(failure['fields']['status'], isNull);
      final handoff = entries.singleWhere((e) => e['event'] == 'download.aria2_handoff');
      final retained = handoff['fields']['retained'] as int;
      expect(retained, greaterThan(0));
      expect(ranges[16]![2], startsWith('bytes=$retained-'));
    },
    skip: !Platform.isLinux,
  );

  test(
    'interrupted bounded OpenList reads retry just the remainder with no second probe',
    () async {
      const size = 10 * mib;
      final digest =
          (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
              .toString();
      await service.setDownloadSpeedLimitKbps(32768);
      try {
        final task = start(15, size, digest: digest);
        await waitFor(task, () => task.state == DownloadStatus.done);
        expect(task.digestVerified, isTrue);
        expect(task.maxConnections, 1);
        expect(ranges[15], [
          'bytes=0-0',
          'bytes=0-8388607',
          'bytes=65536-8454143',
          'bytes=8454144-10485759',
        ]);
      } finally {
        await service.setDownloadSpeedLimitKbps(0);
      }
    },
  );

  test('an active task pauses and disappears on account switch', () async {
    await service.setDownloadSpeedLimitKbps(512);
    final task = start(10, 2 * mib);
    await waitFor(task, () => task.receivedBytes > 0);
    await ApiClient.persistSessionInfo(accessToken: 'other', userId: 2, serverBaseUrl: origin);
    await waitFor(task, () => task.state == DownloadStatus.paused);
    expect(service.currentTasks, isEmpty);
    expect(task.outputPath, isNull);
    await ApiClient.persistSessionInfo(accessToken: 'fixture', userId: 1, serverBaseUrl: origin);
    expect(service.currentTasks, contains(task));
    service.cancelTask(task);
    await service.setDownloadSpeedLimitKbps(0);
  });

  for (final id in [11, 17]) {
    test(
      'aria2 retains ${id == 17 ? 'OpenList' : 'local'} data through interruption and 403',
      () async {
        const size = 12 * mib;
        final digest =
            (await sha256.bind(Stream.fromIterable(List.filled(size ~/ block.length, block))).first)
                .toString();
        final task = start(id, size, digest: digest, aria: true);
        await waitFor(
          task,
          () => task.state == DownloadStatus.done || task.state == DownloadStatus.paused,
        );
        expect(task.state, DownloadStatus.done, reason: '${task.error} ${ranges[id]}');
        expect(links[id], 1);
        expect(ranges[id], contains('HEAD'));
        expect(task.engine, 'Aria2');
        expect(task.digestVerified, isTrue);
        expect(transferred[id], lessThan(size + 2 * mib), reason: '${ranges[id]}');
        final entries = await taskLogs(task);
        final rejected = entries.singleWhere(
          (e) => e['event'] == 'download.aria2_failed' && e['fields']['status'] == 403,
        );
        expect(rejected['fields']['reason'], 'http');
        expect(entries.any((e) => e['event'] == 'download.aria2_handoff'), isFalse);
      },
      skip: !Platform.isLinux,
    );
  }
}
