import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/version.dart';
import 'client_update/installer.dart';
import 'client_update/release.dart';
import 'client_update/transfer.dart';
import 'download_service.dart';
import 'logger_service.dart';

export 'client_update/release.dart';

enum ClientUpdateState { idle, checking, downloading, paused, verifying, ready, installing, failed }

enum ClientNotice { available, downloaded, failed, installed }

class ClientUpdateService extends ChangeNotifier {
  ClientUpdateService({ClientReleaseCatalog? catalog, ClientInstaller? installer})
    : _catalog = catalog ?? ClientReleaseCatalog(),
      _installer = installer ?? ClientInstaller();

  final ClientReleaseCatalog _catalog;
  final ClientInstaller _installer;
  Future<void> Function(ClientNotice kind, String message)? onNotice;
  late SharedPreferences _prefs;
  late final Future<void> initialized = _load();
  bool _started = false, _disposed = false;
  bool centerOpen = false;
  bool automatic = true, autoDownload = false, wifiOnly = true;
  String channel = clientChannel(appVersion), source = 'auto';
  String? _ignored;
  ClientBuild? build;
  ClientRelease? release;
  ClientUpdateState state = ClientUpdateState.idle;
  UpdateTransfer? _transfer;
  int received = 0, speed = 0, attempt = 0;
  String? error, activeSource, retryReason;
  final elapsed = Stopwatch();
  DateTime? lastCheck;
  bool get ignored => release != null && release!.id == _ignored;
  bool get checking => state == ClientUpdateState.checking;
  bool get downloading => state == ClientUpdateState.downloading;
  bool get busy =>
      checking ||
      downloading ||
      state == ClientUpdateState.verifying ||
      state == ClientUpdateState.installing;
  bool get ready => state == ClientUpdateState.ready;
  String get installedVersion => versionLabel(build?.version ?? appVersion);
  bool get available => release?.available == true;
  String get headline => switch (state) {
    ClientUpdateState.checking => '正在检查更新',
    ClientUpdateState.downloading => '正在下载更新包',
    ClientUpdateState.paused => '下载已暂停',
    ClientUpdateState.verifying => '正在校验 SHA-256',
    ClientUpdateState.ready => '更新包已就绪',
    ClientUpdateState.installing => '正在准备安装',
    ClientUpdateState.failed => release == null ? '检查更新失败' : '下载未完成',
    ClientUpdateState.idle =>
      release == null
          ? '当前版本'
          : release!.current
          ? '已是最新版本'
          : release!.blocked != null
          ? '此版本不可安装'
          : ignored
          ? '已忽略此版本'
          : '发现新版本',
  };

  void _state(ClientUpdateState next) {
    state = next;
    if (!_disposed) notifyListeners();
  }

  Future<void> _load() async {
    _prefs = await SharedPreferences.getInstance();
    final saved = _prefs.getString('client_update_channel');
    if (clientChannels.containsKey(saved)) channel = saved!;
    final savedSource = _prefs.getString('client_update_source');
    if (clientSources.containsKey(savedSource)) source = savedSource!;
    automatic = _prefs.getBool('client_update_automatic') ?? true;
    autoDownload = _prefs.getBool('client_update_download') ?? false;
    wifiOnly = _prefs.getBool('client_update_wifi') ?? true;
    _ignored = _prefs.getString('client_update_ignored');
    if (!_disposed) notifyListeners();
  }

  Future<void> startup() async {
    if (_started) return;
    _started = true;
    try {
      await initialized;
      final outcome = await _installer.startup();
      if (outcome != null) {
        LoggerService().info('客户端启动版本核对：$outcome');
        await onNotice?.call(ClientNotice.installed, '$outcome\n当前版本：$appVersionLabel');
      }
      if (!automatic || busy || lastCheck != null || _disposed) return;
      await check();
      if (_disposed || !available || ignored || busy || !automatic) return;
      if (autoDownload && !ready && (!wifiOnly || await _installer.wifi())) {
        await download(background: true);
      } else if (!_disposed) {
        await onNotice?.call(
          ready ? ClientNotice.downloaded : ClientNotice.available,
          release!.version,
        );
      }
    } catch (e) {
      LoggerService().warn('客户端启动检查未完成：${e.runtimeType}');
    }
  }

  Future<void> configure({
    String? newChannel,
    String? newSource,
    bool? startupCheck,
    bool? downloadAutomatically,
    bool? wifi,
    bool? ignore,
  }) async {
    await initialized;
    if (busy) return;
    if (newChannel != null && clientChannels.containsKey(newChannel)) {
      final previous = state;
      _state(ClientUpdateState.checking);
      try {
        if (!await _prefs.setString('client_update_channel', newChannel)) {
          throw const UpdateFailure('保存更新通道失败');
        }
      } catch (_) {
        _state(previous);
        rethrow;
      }
      channel = newChannel;
      LoggerService().info('客户端更新通道已切换 channel=$channel');
      await _checkChannel();
      return;
    }
    if (newSource != null && clientSources.containsKey(newSource)) {
      if (!await _prefs.setString('client_update_source', newSource)) {
        throw const UpdateFailure('保存下载来源失败');
      }
      source = newSource;
    }
    if (ignore != null && release != null) {
      final value = ignore ? release!.id : '';
      if (!await _prefs.setString('client_update_ignored', value)) {
        throw const UpdateFailure('保存忽略设置失败');
      }
      _ignored = value;
    }
    for (final entry in {
      'automatic': startupCheck,
      'download': downloadAutomatically,
      'wifi': wifi,
    }.entries) {
      if (entry.value != null &&
          !await _prefs.setBool('client_update_${entry.key}', entry.value!)) {
        throw const UpdateFailure('保存更新设置失败');
      }
    }
    automatic = startupCheck ?? automatic;
    autoDownload = downloadAutomatically ?? autoDownload;
    wifiOnly = wifi ?? wifiOnly;
    if (!_disposed) notifyListeners();
  }

  Future<void> check() async {
    await initialized;
    if (busy || _disposed) return;
    await _checkChannel();
  }

  Future<void> _checkChannel() async {
    error = retryReason = activeSource = null;
    release = null;
    _transfer = null;
    received = speed = attempt = 0;
    _state(ClientUpdateState.checking);
    try {
      final platform = build ??= await _installer.detect();
      final target = await _catalog.check(platform, channel);
      final root = await _installer.cache();
      if (_disposed) return;
      final transfer = UpdateTransfer(target, Directory(p.join(root.path, target.digest)));
      release = target;
      _transfer = transfer;
      lastCheck = DateTime.now();
      LoggerService().info(
        '客户端检查完成 channel=$channel version=${target.version} available=${target.available} blocked=${target.blocked ?? '-'}',
      );
      if (target.available && await transfer.package.exists()) {
        await transfer.verify(transfer.package, _report);
        _state(ClientUpdateState.ready);
      } else {
        if (target.available) received = await transfer.savedBytes();
        _state(received > 0 ? ClientUpdateState.paused : ClientUpdateState.idle);
      }
    } catch (e) {
      error = _message(e, '无法读取官方版本信息，请稍后重试');
      LoggerService().warn('客户端检查失败 channel=$channel reason=$error');
      _state(ClientUpdateState.failed);
    }
  }

  String _message(Object e, String fallback) => switch (e) {
    UpdateFailure() => e.message,
    FileSystemException() => '无法读写本地更新目录，请检查权限及剩余空间',
    PlatformException() => '系统无法处理此更新包，请检查版本和安装权限',
    _ => fallback,
  };

  final _refresh = Stopwatch()..start();
  void _report(int bytes, int rate, bool verify) {
    final next = verify ? ClientUpdateState.verifying : ClientUpdateState.downloading;
    received = bytes;
    speed = rate;
    if (next != state || _refresh.elapsedMilliseconds >= 200 || bytes == release?.size) {
      _refresh.reset();
      _state(next);
    }
  }

  void pause() {
    if (downloading) _transfer?.pause();
  }

  Future<void> download({bool background = false}) async {
    if (_disposed || !available || ready || busy || _transfer == null) return;
    final transfer = UpdateTransfer(release!, _transfer!.directory);
    _transfer = transfer;
    error = null;
    elapsed
      ..reset()
      ..start();
    _state(ClientUpdateState.downloading);
    final ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_disposed && downloading) notifyListeners();
    });
    try {
      var wifiAt = DateTime.fromMillisecondsSinceEpoch(0);
      await DownloadService().withUpdateBandwidth((throttle) async {
        await transfer.run(
          source,
          _report,
          (label, index, reason) {
            activeSource = label;
            attempt = index;
            retryReason = reason;
            LoggerService().info(
              '客户端更新下载 version=${release!.version} source=$label attempt=$index',
            );
            _state(ClientUpdateState.downloading);
          },
          (n) async {
            if (background &&
                wifiOnly &&
                Platform.isAndroid &&
                DateTime.now().difference(wifiAt).inSeconds >= 2) {
              wifiAt = DateTime.now();
              if (!await _installer.wifi()) {
                transfer.pause();
                retryReason = '已离开 Wi-Fi，暂停自动下载';
                return;
              }
            }
            await throttle(n);
          },
        );
      }, () => transfer.stopped);
    } catch (e) {
      if (!transfer.stopped) error = _message(e, '客户端更新包下载失败');
    } finally {
      ticker.cancel();
      elapsed.stop();
      speed = 0;
    }
    if (_disposed) return;
    if (transfer.stopped) {
      LoggerService().info('客户端更新下载已暂停');
      _state(ClientUpdateState.paused);
    } else if (error != null) {
      LoggerService().warn('更新包下载失败：$error');
      _state(ClientUpdateState.failed);
      await onNotice?.call(ClientNotice.failed, error!);
    } else {
      LoggerService().info('客户端更新包校验通过 version=${release!.version}');
      _state(ClientUpdateState.ready);
      await onNotice?.call(ClientNotice.downloaded, release!.version);
    }
  }

  Future<String?> install(ClientRelease selected) async {
    if (!ready || selected != release || !available) throw const UpdateFailure('更新版本已变化，请重新检查');
    final transfer = _transfer!;
    error = null;
    _state(ClientUpdateState.installing);
    try {
      await transfer.verify(transfer.package, _report);
      _state(ClientUpdateState.installing);
      LoggerService().info('已确认安装客户端更新 version=${selected.version} type=${build!.package.name}');
      final outcome = await _installer.install(build!, selected, transfer.package);
      _state(ClientUpdateState.ready);
      return outcome;
    } catch (e) {
      error = _message(e, '无法启动更新安装程序，请查看系统安装权限');
      LoggerService().warn('客户端安装未启动：$error');
      _state(await transfer.package.exists() ? ClientUpdateState.ready : ClientUpdateState.failed);
      throw UpdateFailure(error!);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    onNotice = null;
    _transfer?.pause();
    super.dispose();
  }
}
