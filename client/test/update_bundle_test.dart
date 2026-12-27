import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../tool/sena_update.dart' as helper;

void main() {
  late Directory base;
  late helper.BundleSwap swap;
  const folder = 'Sena-Repo_Windows_dev-abcdef1_amd64';
  setUp(() async {
    base = await Directory.systemTemp.createTemp('sena-update-');
    final root = await Directory(p.join(base.path, 'install')).create();
    swap = helper.BundleSwap(root, await root.createTemp('.sena-update-'));
    await swap.next.create();
  });
  tearDown(() async => base.delete(recursive: true));

  Future<File> bundle({String? extra}) async {
    final entries = Archive();
    for (final name in [
      'sena_repo.exe',
      'sena_update.exe',
      'data/icudtl.dat',
      if (extra != null) extra,
    ]) {
      entries.addFile(ArchiveFile.string('$folder/$name', 'new'));
    }
    return File(p.join(base.path, '$folder.zip')).writeAsBytes(ZipEncoder().encode(entries));
  }

  test(
    'portable bundle rollback restores the old binary and leaves user files untouched',
    () async {
      final installed = await File(p.join(swap.root.path, 'sena_repo.exe')).writeAsString('old');
      final user = await File(p.join(swap.root.path, 'custom.txt')).writeAsString('local');
      await helper.unpack(await bundle(), swap.next);
      await swap.apply();
      expect(await installed.readAsString(), 'new');
      expect(await user.readAsString(), 'local');
      await swap.rollback();
      expect(await installed.readAsString(), 'old');
      expect(await user.readAsString(), 'local');
      expect(await File(p.join(swap.root.path, 'sena_update.exe')).exists(), isFalse);
    },
  );

  test('malformed archive cannot write outside the staging directory', () async {
    await expectLater(
      helper.unpack(await bundle(extra: '../outside.txt'), swap.next),
      throwsA(anything),
    );
    expect(await File(p.join(swap.stage.path, 'outside.txt')).exists(), isFalse);
    expect(await File(p.join(swap.root.path, 'sena_repo.exe')).exists(), isFalse);
  });
}
