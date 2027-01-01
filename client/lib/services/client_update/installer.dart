import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../download_service.dart';
import '../logger_service.dart';
import 'release.dart';

class ClientInstaller {
  static const _native = MethodChannel('com.github.senarepo/installer');
  static String get _helper => Platform.isWindows ? 'sena_update.exe' : 'sena_update';
  static Directory get _bundle => File(Platform.resolvedExecutable).parent;

  Future<ClientBuild> detect() async {
    final arch = Abi.current().toString().split('_').last;
    if (Platform.isAndroid) {
      final code = await _native.invokeMethod<int>('installedCode');
      return ClientBuild(ClientPackage.apk, arch, androidCode: code);
    }
    if (Platform.isMacOS && (Abi.current() == Abi.macosArm64 || Abi.current() == Abi.macosX64)) {
      return ClientBuild(ClientPackage.dmg, Abi.current() == Abi.macosArm64 ? 'arm64' : 'x86_64');
    }
    if (Platform.isWindows && Abi.current() == Abi.windowsX64) {
      final installed = await _bundle.list().any(
        (entry) =>
            RegExp(r'^unins\d+\.exe$', caseSensitive: false).hasMatch(p.basename(entry.path)),
      );
      return ClientBuild(installed ? ClientPackage.setup : ClientPackage.zip, 'amd64');
    }
    if (Platform.isLinux && (Abi.current() == Abi.linuxX64 || Abi.current() == Abi.linuxArm64)) {
      final arch = Abi.current() == Abi.linuxArm64 ? 'arm64' : 'amd64';
      final appDir = Platform.environment['APPDIR'];
      if (Platform.environment['APPIMAGE']?.isNotEmpty == true &&
          appDir != null &&
          p.isWithin(appDir, Platform.resolvedExecutable)) {
        return ClientBuild(ClientPackage.image, arch);
      }
      for (final (kind, tool, args) in [
        (ClientPackage.deb, '/usr/bin/dpkg-query', ['-S', Platform.resolvedExecutable]),
        (ClientPackage.rpm, '/usr/bin/rpm', ['-qf', Platform.resolvedExecutable]),
      ]) {
        if (await File(tool).exists() && (await Process.run(tool, args)).exitCode == 0) {
          return ClientBuild(kind, arch);
        }
      }
      if (p.isWithin('/usr', _bundle.path) || _bundle.path == '/opt/sena-repo') {
        throw const UpdateFailure('无法确定系统安装包类型，请通过原软件包管理器更新');
      }
      return ClientBuild(ClientPackage.tar, arch);
    }
    throw const UpdateFailure('当前平台没有可用的官方客户端安装包');
  }

  Future<bool> wifi() async =>
      !Platform.isAndroid || await _native.invokeMethod<bool>('isWifi') == true;

  Future<Directory> cache() async => Directory(
    p.join((await getApplicationSupportDirectory()).path, 'client-updates'),
  ).create(recursive: true);

  Future<String?> startup() async {
    if (clientCommit.isEmpty) return null;
    final root = await cache();
    final pending = File(p.join(root.path, 'pending'));
    final result = File(p.join(root.path, 'result'));
    final running = File(p.join(root.path, 'running'));
    await running.writeAsString(clientCommit, flush: true);
    if (await result.exists()) {
      final reason = await result.readAsString();
      await result.delete();
      if (await pending.exists()) await pending.delete();
      return switch (reason) {
        'rollback' => '新版启动失败，已恢复原客户端。',
        'installer' => '系统安装程序未完成更新，已重新打开客户端。',
        _ => '上次更新异常，请检查安装目录中保留的 .sena-update- 备份。',
      };
    }
    if (!await pending.exists()) return null;
    final target = await pending.readAsString();
    await pending.delete();
    if (target == clientCommit) {
      await for (final item in root.list(followLinks: false)) {
        if (item is Directory &&
            RegExp(r'^(?:handoff-[A-Za-z0-9]+|[0-9a-f]{64})$').hasMatch(p.basename(item.path))) {
          try {
            await item.delete(recursive: true);
          } on FileSystemException {
            LoggerService().warn('客户端更新缓存稍后清理');
          }
        }
      }
      return '客户端更新成功';
    }
    return '上次安装未完成，仍在使用原版本。';
  }

  Future<void> _idle() async {
    if (!await DownloadService().readyForClientInstall()) {
      throw const UpdateFailure('请先暂停游戏下载，等待解压完成，并完成或取消补丁操作。');
    }
  }

  Future<String?> install(ClientBuild build, ClientRelease target, File file) async {
    await _idle();
    final root = await cache();
    final pending = File(p.join(root.path, 'pending'));
    await pending.writeAsString(target.commit, flush: true);
    try {
      switch (build.package) {
        case ClientPackage.apk:
          final started = await _native.invokeMethod<bool>('installUpdate', {
            'filePath': file.path,
            'versionCode': target.androidCode,
          });
          if (started != true) throw const UpdateFailure('请允许 Sena Repo 安装应用，返回后再次点击「安装更新」。');
          return null;
        case ClientPackage.dmg:
          if (!Platform.isMacOS || (await Process.run('/usr/bin/open', [file.path])).exitCode != 0) {
            throw UpdateFailure('无法打开磁盘映像，请手动打开 ${file.path}');
          }
          return '已打开磁盘映像。请按 ⌘Q 退出 Sena Repo，将新版拖入「应用程序」并选择替换，然后重新打开。';
        case ClientPackage.deb:
        case ClientPackage.rpm:
          if (!await File('/usr/bin/xdg-open').exists() ||
              (await Process.run('/usr/bin/xdg-open', [file.path])).exitCode != 0) {
            throw UpdateFailure('未找到可用的软件安装器，请手动打开 ${file.path}');
          }
          return '已交给系统软件安装器。请退出客户端，按系统提示安装后重新打开。';
        default:
          await _handoff(root, build.package, file, target);
          return null;
      }
    } catch (_) {
      if (await pending.exists()) await pending.delete();
      rethrow;
    }
  }

  Future<void> _handoff(Directory root, ClientPackage kind, File file, ClientRelease target) async {
    final source = File(p.join(_bundle.path, _helper));
    if (!await source.exists()) throw UpdateFailure('缺少独立更新组件，请手动安装已验证的更新包：${file.path}');
    final app = kind == ClientPackage.image
        ? Platform.environment['APPIMAGE']!
        : Platform.resolvedExecutable;
    if (!p.isAbsolute(app) ||
        await FileSystemEntity.type(app, followLinks: false) != FileSystemEntityType.file) {
      throw const UpdateFailure('无法确认客户端安装位置');
    }
    final job = await root.createTemp('handoff-');
    final helper = await source.copy(p.join(job.path, _helper));
    if (Platform.isLinux) {
      final chmod = await Process.run('/bin/chmod', ['u+x', helper.path]);
      if (chmod.exitCode != 0) throw const UpdateFailure('更新组件没有执行权限');
    }
    final lock = await File(p.join(job.path, 'parent.lock')).open(mode: FileMode.append);
    try {
      await lock.lock();
      final environment = Map<String, String>.of(Platform.environment);
      for (final name in ['APPIMAGE', 'APPDIR', 'LD_LIBRARY_PATH', 'ARGV0', 'OWD']) {
        environment.remove(name);
      }
      await Process.start(
        helper.path,
        [kind.name, app, file.path, target.digest, target.commit],
        workingDirectory: job.path,
        mode: ProcessStartMode.detached,
        includeParentEnvironment: false,
        environment: environment,
      );
      final ready = File(p.join(job.path, 'ready'));
      final timer = Stopwatch()..start();
      while (timer.elapsed.inSeconds < 120) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (!await ready.exists()) continue;
        final result = await ready.readAsString();
        if (result.isEmpty) continue;
        if (result != 'ready') throw const UpdateFailure('准备安装失败，请检查客户端目录的写入权限和剩余空间');
        await _idle();
        LoggerService().info('更新程序已就绪，即将退出客户端 target=${target.version}');
        await LoggerService().flush();
        await _idle();
        File(p.join(job.path, 'go')).writeAsStringSync('go', flush: true);
        exit(0);
      }
      throw const UpdateFailure('更新程序启动超时，请检查程序执行权限');
    } finally {
      await lock.close();
    }
  }
}
