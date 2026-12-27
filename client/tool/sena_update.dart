import 'dart:async';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sena_repo/services/archive_safety.dart';

Future<void> executable(File file) async {
  if (Platform.isWindows) return;
  final result = await Process.run('/bin/chmod', ['u+x', file.path]);
  if (result.exitCode != 0) throw StateError('chmod');
}

Future<void> unpack(File archive, Directory output) async {
  final zip = archive.path.endsWith('.zip');
  final prefix = p.basename(archive.path).replaceFirst(RegExp(r'\.(zip|tar\.gz)$'), '');
  final tar = File(p.join(output.parent.path, 'bundle.tar'));
  if (!zip) await archive.openRead().transform(gzip.decoder).pipe(tar.openWrite());
  final stream = InputFileStream(zip ? archive.path : tar.path);
  try {
    final entries = zip
        ? ZipDecoder().decodeStream(stream, verify: true)
        : TarDecoder().decodeStream(stream, verify: true);
    final seen = <String>{};
    for (final entry in entries) {
      final parts = safeArchiveRelativePath(entry.name).split('/');
      if (parts.first != prefix || entry.isSymbolicLink || entry.isHardLink) {
        throw StateError('invalid bundle');
      }
      if (!entry.isFile) continue;
      final relative = parts.skip(1).join('/');
      if (relative.isEmpty || !seen.add(Platform.isWindows ? relative.toLowerCase() : relative)) {
        throw StateError('invalid file');
      }
      final file = File(p.join(output.path, relative));
      await file.parent.create(recursive: true);
      final sink = OutputFileStream(file.path);
      try {
        entry.writeContent(sink);
      } finally {
        sink.closeSync();
      }
      if (await file.length() != entry.size) throw StateError('incomplete bundle');
      if (!zip && entry.mode & 0x49 != 0) await executable(file);
    }
    final suffix = zip ? '.exe' : '';
    if (!seen.contains('sena_repo$suffix') ||
        !seen.contains('sena_update$suffix') ||
        !seen.contains('data/icudtl.dat')) {
      throw StateError('missing runtime');
    }
  } finally {
    stream.closeSync();
    if (await tar.exists()) await tar.delete();
  }
}

class BundleSwap {
  BundleSwap(this.root, this.stage);
  final Directory root, stage;
  Directory get next => Directory(p.join(stage.path, 'next'));
  final _changed = <(File, File?)>[];

  Future<void> apply({bool atomicImage = false}) async {
    final tree = await SafeFileTree.open(root.path);
    await for (final file in next.list(recursive: true, followLinks: false)) {
      if (file is Directory) continue;
      if (file is! File) throw StateError('invalid entry');
      final relative = safeArchiveRelativePath(p.relative(file.path, from: next.path));
      if (relative.contains('/')) {
        await tree.ensureDirectory(relative.substring(0, relative.lastIndexOf('/')));
      }
      final target = File(await tree.checkedPath(relative));
      File? backup;
      if (await target.exists()) {
        backup = File(p.join(stage.path, 'previous', relative));
        await backup.parent.create(recursive: true);
        if (atomicImage) {
          await target.copy(backup.path);
          await executable(backup);
        } else {
          await target.rename(backup.path);
        }
      }
      _changed.add((target, backup));
      await file.rename(target.path);
    }
  }

  Future<void> rollback() async {
    for (final (target, backup) in _changed.reversed) {
      if (await target.exists()) await target.delete();
      if (backup != null) await backup.rename(target.path);
    }
  }
}

Future<void> _setup(File installer, Directory root) async {
  final result = await Process.run(
    p.join(Platform.environment['SystemRoot']!, r'System32\WindowsPowerShell\v1.0\powershell.exe'),
    [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'''
$ErrorActionPreference = 'Stop'
$argsForSetup = '/SILENT /NORESTART /DIR="' + $env:SENA_DEST + '"'
$setup = Start-Process -FilePath $env:SENA_SETUP -ArgumentList $argsForSetup -Verb RunAs -PassThru -Wait
exit $setup.ExitCode
''',
    ],
    environment: {'SENA_SETUP': installer.path, 'SENA_DEST': root.path},
  );
  if (result.exitCode != 0) throw StateError('installer cancelled or failed');
}

Future<bool> _launch(File executable, File running, String sha) async {
  final process = await Process.start(
    executable.path,
    [],
    workingDirectory: executable.parent.path,
  );
  unawaited(process.stdout.drain<void>());
  unawaited(process.stderr.drain<void>());
  var exited = false;
  unawaited(
    process.exitCode.then((_) {
      exited = true;
    }),
  );
  for (var i = 0; i < 120; i++) {
    if (await running.exists() && await running.readAsString() == sha) return true;
    if (exited) throw StateError('startup failed');
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  // Never overwrite a running application if its startup acknowledgement is delayed.
  return false;
}

Future<void> main(List<String> args) async {
  if (args.length != 5) exit(2);
  final job = File(Platform.resolvedExecutable).parent;
  final cache = job.parent;
  final ready = File(p.join(job.path, 'ready'));
  final (kind, app, package, digest, sha) = (
    args[0],
    File(args[1]),
    File(args[2]),
    args[3],
    args[4],
  );
  BundleSwap? swap;
  var launched = false;
  var retain = false;
  try {
    if (!p.basename(job.path).startsWith('handoff-') ||
        p.basename(cache.path) != 'client-updates' ||
        !RegExp(r'^[0-9a-f]{40}$').hasMatch(sha) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        !p.equals(package.parent.path, p.join(cache.path, digest)) ||
        !await app.exists() ||
        !(Platform.isWindows ? {'zip', 'setup'} : {'tar', 'image'}).contains(kind) ||
        (kind != 'image' &&
            p.basename(app.path) != (Platform.isWindows ? 'sena_repo.exe' : 'sena_repo')) ||
        (await sha256.bind(package.openRead()).first).toString() != digest) {
      throw StateError('invalid handoff');
    }
    if (kind != 'setup') {
      final stage = await app.parent.createTemp('.sena-update-');
      swap = BundleSwap(app.parent, stage);
      await swap.next.create();
      if (kind == 'image') {
        final staged = await package.copy(p.join(swap.next.path, p.basename(app.path)));
        await executable(staged);
      } else {
        await unpack(package, swap.next);
      }
    }
    await ready.writeAsString('ready', flush: true);
    final lock = await File(p.join(job.path, 'parent.lock')).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
    } finally {
      await lock.close();
    }
    if (!await File(p.join(job.path, 'go')).exists()) return;
    launched = true;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (swap != null) {
      await swap.apply(atomicImage: kind == 'image');
    } else {
      await _setup(package, app.parent);
    }
    retain = !await _launch(app, File(p.join(cache.path, 'running')), sha);
  } catch (error) {
    if (!launched) {
      await ready.writeAsString('failed');
    } else {
      try {
        await swap?.rollback();
        await File(
          p.join(cache.path, 'result'),
        ).writeAsString(swap == null ? 'installer' : 'rollback');
        await Process.start(
          app.path,
          [],
          mode: ProcessStartMode.detached,
          workingDirectory: app.parent.path,
        );
      } catch (_) {
        retain = true;
        await File(p.join(cache.path, 'result')).writeAsString('failed');
      }
    }
    exitCode = 1;
  } finally {
    if (!retain && swap != null) await swap.stage.delete(recursive: true);
    if (launched) exit(exitCode);
  }
}
