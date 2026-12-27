import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../logged_http.dart' as http;
import '../logger_service.dart';
import 'release.dart';

typedef TransferProgress = void Function(int received, int speed, bool verifying);

class UpdateTransfer {
  UpdateTransfer(this.release, this.directory, {http.Client Function()? client})
    : _newClient = client ?? http.Client.new;

  final ClientRelease release;
  final Directory directory;
  final http.Client Function() _newClient;
  http.Client? _active;
  bool _stopped = false;
  bool get stopped => _stopped;
  File get package => File('${directory.path}/${release.filename}');
  File get partial => File('${package.path}.part');

  void pause() {
    _stopped = true;
    _active?.close();
  }

  Future<int> savedBytes() async {
    if (await package.exists()) return await package.length();
    if (!await partial.exists()) return 0;
    final size = await partial.length();
    if (size > release.size) {
      await partial.delete();
      return 0;
    }
    return size;
  }

  Future<void> verify(File file, TransferProgress report) async {
    final timer = Stopwatch()..start();
    var bytes = 0;
    var last = 0;
    report(0, 0, true);
    final stream = file.openRead().map((chunk) {
      if (stopped) throw const UpdateFailure('已暂停');
      bytes += chunk.length;
      final ms = timer.elapsedMilliseconds;
      if (ms - last >= 200 || bytes == release.size) {
        report(bytes, ms == 0 ? 0 : bytes * 1000 ~/ ms, true);
        last = ms;
      }
      return chunk;
    });
    final digest = (await sha256.bind(stream).first).toString();
    if (bytes != release.size || digest != release.digest) {
      await file.delete();
      throw const UpdateFailure('安装包 SHA-256 校验失败，已清除无效文件');
    }
  }

  Future<void> run(
    String preference,
    TransferProgress report,
    void Function(String source, int attempt, String? reason) onAttempt,
    Future<void> Function(int) throttle,
  ) async {
    await directory.create(recursive: true);
    if (await package.exists()) {
      await verify(package, report);
      return;
    }
    final sources = switch (preference) {
      'github' => ['github', 'github'],
      'mirror' => ['mirror', 'mirror'],
      _ => ['github', 'mirror', 'github'],
    };
    String? reason;
    for (final (i, source) in sources.indexed) {
      if (stopped) return;
      onAttempt(source, i + 1, reason);
      final client = _newClient();
      _active = client;
      try {
        final offset = await savedBytes();
        if (offset < release.size) {
          report(offset, 0, false);
          await _receive(client, source, offset, report, throttle);
        }
        if (stopped) return;
        await verify(partial, report);
        if (!stopped) await partial.rename(package.path);
        return;
      } on FileSystemException {
        throw const UpdateFailure('无法写入更新缓存，请检查本机权限和剩余空间');
      } catch (e) {
        if (stopped) return;
        reason = switch (e) {
          UpdateFailure() => e.message,
          TimeoutException() => '连续 10 秒未收到数据',
          HandshakeException() => 'HTTPS 证书验证失败',
          _ => '连接中断，请检查网络',
        };
        LoggerService().warn('客户端更新下载失败 source=$source attempt=${i + 1} reason=$reason');
      } finally {
        client.close();
        _active = null;
      }
    }
    throw UpdateFailure(reason ?? '下载失败');
  }

  Future<void> _receive(
    http.Client client,
    String source,
    int offset,
    TransferProgress report,
    Future<void> Function(int) throttle,
  ) async {
    const timeout = Duration(seconds: 10);
    var uri = source == 'github' ? release.url : Uri.parse('https://gh-proxy.com/${release.url}');
    for (var hop = 0; hop < 6; hop++) {
      if (stopped) return;
      if (uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.port != 443 ||
          !(uri.host == 'github.com' ||
              uri.host.endsWith('.githubusercontent.com') ||
              source == 'mirror' &&
                  (uri.host == 'gh-proxy.com' || uri.host.endsWith('.gh-proxy.com')))) {
        throw const UpdateFailure('拒绝非官方或不安全的重定向');
      }
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll({
          'Accept-Encoding': 'identity',
          'User-Agent': 'Sena-Repo-Updater',
          if (offset > 0) 'Range': 'bytes=$offset-',
        });
      // Redirects from GitHub can contain expiring credentials.
      final resp =
          await (hop == 0 ? http.sendLogged(client, req, label: '客户端更新包') : client.send(req))
              .timeout(timeout);
      final status = resp.statusCode;
      if (status >= 300 && status < 400) {
        await resp.stream.listen((_) {}).cancel();
        final next = resp.headers['location'];
        if (next == null) throw const UpdateFailure('下载地址缺失');
        uri = uri.resolve(next);
        continue;
      }
      if (status == 416 && offset > 0) {
        await partial.delete();
        throw const UpdateFailure('断点范围失效，重新下载');
      }
      if (status == 200) offset = 0;
      if (status != 206 && status != 200) throw UpdateFailure('下载请求失败（HTTP $status）');
      if (status == 206 &&
              resp.headers['content-range'] !=
                  'bytes $offset-${release.size - 1}/${release.size}' ||
          resp.contentLength != null && resp.contentLength != release.size - offset ||
          (resp.headers['content-type'] ?? '').contains('text/html') ||
          (resp.headers['content-encoding'] ?? 'identity') != 'identity') {
        throw const UpdateFailure('更新包响应范围或大小异常');
      }
      final file = await partial.open(mode: offset > 0 ? FileMode.append : FileMode.write);
      try {
        if (await file.length() != offset) throw const UpdateFailure('本地更新缓存发生变化');
        final timer = Stopwatch()..start();
        var bytes = offset, last = offset, speed = 0;
        await for (final chunk in resp.stream.timeout(timeout)) {
          if (stopped) return;
          if (bytes + chunk.length > release.size) throw const UpdateFailure('下载超过预期大小');
          await throttle(chunk.length);
          if (stopped) return;
          await file.writeFrom(chunk);
          bytes += chunk.length;
          if (timer.elapsedMilliseconds >= 500) {
            speed = (bytes - last) * 1000 ~/ timer.elapsedMilliseconds;
            timer.reset();
            last = bytes;
          }
          report(bytes, speed, false);
        }
        if (bytes != release.size) throw const UpdateFailure('更新包传输提前结束');
        await file.flush();
        return;
      } finally {
        await file.close();
      }
    }
    throw const UpdateFailure('下载重定向次数过多');
  }
}
