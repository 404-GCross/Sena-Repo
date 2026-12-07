import "dart:io";

import 'logger_service.dart';

class FileOpenService {
  static Future<bool> openTargetFolder(String path) => LoggerService().action(
    'files',
    'folder.open',
    '打开目标文件夹',
    () async {
      final target = await _folderFor(path);
      if (target == null) return false;

      await _openPath(target);
      return true;
    },
    succeeded: (opened) => opened,
    describe: (opened) => opened ? '已交给文件管理器' : '文件或目录不存在',
  );

  static Future<String?> _folderFor(String path) async {
    final type = await FileSystemEntity.type(path);
    if (type == FileSystemEntityType.directory) return path;
    if (type == FileSystemEntityType.file) return File(path).parent.path;
    return null;
  }

  static Future<void> _openPath(String path) async {
    if (Platform.isWindows) {
      await Process.start("explorer.exe", [
        path,
      ], mode: ProcessStartMode.detached);
      return;
    }
    if (Platform.isMacOS) {
      await Process.start("open", [path], mode: ProcessStartMode.detached);
      return;
    }
    await Process.start("xdg-open", [path], mode: ProcessStartMode.detached);
  }
}
