import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sena_repo/models/game.dart';
import 'package:sena_repo/services/download_layout.dart';
import 'package:sena_repo/services/download_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'default follows selected server version; preference only affects new tasks',
    () async {
      SharedPreferences.setMockInitialValues({});
      final version = GameVersion.fromJson({
        'id': 1426,
        'filename': 'Amairo Chocolata 3.zip',
        'library_relative_path': 'Escu_de/Amairo Chocolata 3.zip',
      });
      String target(DownloadLayout layout) => downloadRelativeTarget(
        layout,
        filename: version.filename,
        company: '资料会社',
        game: '巧可甜恋3',
        libraryPath: version.libraryRelativePath,
      );
      final relative = target(await DownloadLayout.load());
      expect(relative, 'Escu_de/Amairo Chocolata 3');
      final task = DownloadTask(
        gameId: 3,
        versionId: version.id,
        fileName: version.filename,
        downloadUrl: '',
        gameName: '巧可甜恋3',
        companyName: '资料会社',
        installRelative: relative,
      );
      await DownloadLayout.metadata.save();
      expect(target(await DownloadLayout.load()), '资料会社/巧可甜恋3');
      expect(
        DownloadTask.fromSaved(task.toJson(), {}).installRelative,
        relative,
      );
      final old = task.toJson()..remove('installRelative');
      expect(DownloadTask.fromSaved(old, {}).installRelative, isNull);
    },
  );

  test(
    'loose archives get a game directory; source folders and APK names are preserved',
    () {
      String path(String file, String? relative, {bool inside = false}) =>
          downloadRelativeTarget(
            DownloadLayout.server,
            filename: file,
            libraryPath: relative,
            company: '资料会社',
            game: '作品',
            insideGameFolder: inside,
          );
      expect(path('Game.7z', 'Studio/Game/Game.7z'), 'Studio/Game');
      expect(path('PC.rar', 'Studio/Game/PC.rar', inside: true), 'Studio/Game');
      expect(path('Game.apk', 'Studio/Game/Game.apk'), 'Studio/Game/Game.apk');
      expect(path('Game.tar.gz', 'Game.tar.gz'), 'Game');
      for (final invalid in [
        null,
        '../Game.zip',
        '/disk/Game.zip',
        r'D:\lib\Game.zip',
        'Studio/Other.zip',
      ]) {
        expect(path('Game.zip', invalid), 'Game');
      }
      expect(path('NUL.zip', 'CON/NUL.zip'), '_CON/_NUL');
    },
  );
}
