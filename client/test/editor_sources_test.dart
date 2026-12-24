import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sena_repo/screens/game_edit/pending_image.dart';
import 'package:sena_repo/widgets/source_dialogs.dart';

void main() {
  test('replacing and clearing previews only removes owned images, even during a write', () async {
    final dir = await Directory.systemTemp.createTemp('sena-edit-');
    addTearDown(() => dir.delete(recursive: true));
    final original = await File('${dir.path}/original.png').writeAsString('local');
    final cover = PendingImage();
    final background = PendingImage();
    await cover.stage(dir, '.png', [1]);
    final previous = File(cover.path!);
    await background.stage(dir, '.jpg', [2]);
    await cover.stage(dir, '.png', [3]);
    expect(await previous.exists(), isFalse);
    expect(await File(cover.path!).readAsBytes(), [3]);
    final pending = cover.stage(dir, '.jpg', [4]);
    await cover.clear();
    await pending;
    expect(cover.path, isNull);
    expect(await File(background.path!).readAsBytes(), [2]);
    await background.clear();
    expect((await dir.list().single).path, original.path);
    expect(await original.readAsString(), 'local');
  });

  for (final setup in [true, false]) {
    testWidgets('OpenList directory uses ${setup ? 'setup fields' : 'server id only'}', (
      tester,
    ) async {
      final source = <String, dynamic>{
        'type': 'openlist',
        'id': 99,
        'name': 'library',
        'source_name': 'library',
        'base_url': 'https://source.test',
        'username': 'fixture',
        'password': 'fixture',
      };
      Map<String, dynamic>? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showDialog<Map<String, dynamic>>(
                  context: context,
                  builder: (_) => SourceDirectoryDialog(
                    setup: setup,
                    purposeLabel: '补丁',
                    patchRoot: true,
                    fileSources: [source],
                    initial: {
                      ...source,
                      'source_id': 99,
                      'source_type': 'openlist',
                      'path': '/Patches',
                    },
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('本地映射'));
      await tester.tap(find.text('本地映射'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(result, {
        'path': '/Patches',
        'source_type': 'openlist',
        'analysis_mode': 'auto',
        if (setup) ...{
          for (final key in ['source_name', 'base_url', 'username', 'password']) key: source[key],
        } else
          'source_id': 99,
      });
    });
  }
}
