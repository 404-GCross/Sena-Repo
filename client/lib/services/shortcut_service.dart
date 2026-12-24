/// Windows desktop shortcuts and game executable discovery.
library;

import "dart:io";
import 'logger_service.dart';

import "logged_http.dart" as http;
import "package:path_provider/path_provider.dart";
import "package:shared_preferences/shared_preferences.dart";

import "api_client.dart";

class ShortcutService {
  static Future<List<String>> findAllExecutables(String dir, {String? gameName}) async {
    if (gameName != null && gameName.isNotEmpty && !gameName.contains(RegExp(r'[/\\]')) && gameName != '..') {
      final child = '$dir${Platform.pathSeparator}$gameName';
      if (await FileSystemEntity.type(child, followLinks: false) == FileSystemEntityType.directory) {
        final matches = await _scanExes(child);
        if (matches.isNotEmpty) return matches;
      }
    }
    return _scanExes(dir);
  }

  static Future<List<String>> _scanExes(String dir) async {
    final files = <({String path, bool root, int size})>[];
    try {
      await for (final file in Directory(dir).list(recursive: true, followLinks: false)) {
        if (file is! File) continue;
        final name = file.uri.pathSegments.last.toLowerCase();
        if (!name.endsWith('.exe') && (Platform.isLinux || Platform.isWindows ||
            (name.contains('.') && !name.endsWith('.sh') && !name.endsWith('.x86_64') && !name.endsWith('.bin')))) {
          continue;
        }
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file) {
          files.add((path: file.path, root: file.parent.path == dir, size: stat.size));
        }
      }
    } on FileSystemException catch (error) {
      LoggerService().warn('可执行文件扫描未完成 code=${error.osError?.errorCode}');
    }
    files.sort((a,b) => a.root == b.root ? b.size.compareTo(a.size) : (a.root ? -1 : 1));
    return [for (final file in files) file.path];
  }

  /// Download cover to a local path. Returns the local file path or null.
  static Future<String?> downloadCover(String coverUrl, String gameName) async {
    if (coverUrl.isEmpty) return null;
    try {
      final dir = await getApplicationSupportDirectory();
      final iconsDir = Directory("${dir.path}/shortcut_icons");
      if (!await iconsDir.exists()) await iconsDir.create(recursive: true);
      final ext = coverUrl.contains(".png") ? ".png" : ".jpg";
      final dest = File("${iconsDir.path}/${_safeName(gameName)}$ext");
      if (await dest.exists()) return dest.path; // Already cached

      final resp = await http.get(
        Uri.parse(coverUrl),
        headers: mediaHeadersFor(coverUrl),
      );
      if (resp.statusCode == 200) {
        await dest.writeAsBytes(resp.bodyBytes);
        // On Windows, try to convert to .ico using PowerShell
        if (Platform.isWindows) {
          return await _convertToIco(dest.path) ?? dest.path;
        }
        return dest.path;
      }
    } catch (_) {}
    return null;
  }

  /// Create a desktop shortcut.
  static Future<bool> createShortcut({
    required String gameName,
    required String exePath,
    required String? coverPath,
    String? workingDir,
  }) => LoggerService().action('desktop', 'shortcut.create', '创建桌面快捷方式', () async {
    if (!Platform.isWindows) return false;
    return _createWindowsShortcut(gameName, exePath, coverPath, workingDir);
  }, succeeded: (created) => created, describe: (created) => created ? '已创建' :
      (Platform.isWindows ? '未找到桌面目录或未生成快捷方式文件' : '当前平台不支持'));

  /// Escape a string for safe use inside a PowerShell double-quoted string.
  /// Backtick is the PowerShell escape char; backslash is literal and left as-is.
  static String _psEscape(String s) {
    return s
        .replaceAll('`', '``')
        .replaceAll('\$', '`\$')
        .replaceAll('"', '""');
  }

  static Future<bool> _createWindowsShortcut(
      String name, String target, String? iconPath, [String? workingDir]) async {
    final desktopDir = _desktopDir();
    if (desktopDir == null) return false;
    final lnkPath = "$desktopDir\\${_safeName(name)}.lnk";

    // Build PowerShell script to create shortcut (values escaped to prevent injection)
    const es = _psEscape; // shorthand
    final script = StringBuffer();
    script.writeln(r'$WshShell = New-Object -ComObject WScript.Shell');
    script.writeln(r'$Shortcut = $WshShell.CreateShortcut("' + es(lnkPath) + r'")');
    script.writeln(r'$Shortcut.TargetPath = "' + es(target) + r'"');
    script.writeln(r'$Shortcut.WorkingDirectory = "' +
        es(workingDir ?? File(target).parent.path) + r'"');
    if (iconPath != null && File(iconPath).existsSync()) {
      script.writeln(r'$Shortcut.IconLocation = "' + es(iconPath) + r'"');
    }
    script.writeln(r'$Shortcut.Save()');

    final result = await Process.run(
      "powershell", ["-NoProfile", "-Command", script.toString()],
    );
    if (result.exitCode != 0) {
      final err = (result.stderr as String?)?.trim() ?? "";
      if (err.isNotEmpty) throw Exception(err);
    }
    return File(lnkPath).existsSync();
  }

  static String? _customDir;
  static String? get customDesktopDir => _customDir;

  static Future<void> setCustomDesktopDir(String? dir) async {
    _customDir = dir;
    final prefs = await SharedPreferences.getInstance();
    if (dir != null) {
      await prefs.setString("shortcut_desktop_dir", dir);
    } else {
      await prefs.remove("shortcut_desktop_dir");
    }
  }

  static Future<void> loadCustomDesktopDir() async {
    final prefs = await SharedPreferences.getInstance();
    _customDir = prefs.getString("shortcut_desktop_dir");
  }

  static String? _desktopDir() {
    if (_customDir != null && _customDir!.isNotEmpty) return _customDir;
    final home = Platform.environment["HOME"] ??
        Platform.environment["USERPROFILE"];
    if (home == null) return null;
    return "$home/Desktop";
  }

  static String _safeName(String name) {
    return name.replaceAll(RegExp(r'[<>:"/\\|?*]'), "_").trim();
  }

  /// Try to convert an image to .ico on Windows using PowerShell.
  static Future<String?> _convertToIco(String imagePath) async {
    try {
      final icoPath = imagePath.replaceAll(RegExp(r'\.[^.]+$'), ".ico");
      if (File(icoPath).existsSync()) return icoPath;

      // Use PowerShell to convert (requires .NET)
      final script = '''
Add-Type -AssemblyName System.Drawing
\$img = [System.Drawing.Image]::FromFile("${imagePath.replaceAll('\\', '\\\\')}")
\$ico = [System.Drawing.Icon]::FromHandle((New-Object System.Drawing.Bitmap(\$img, 256, 256)).GetHicon())
\$fs = [System.IO.File]::OpenWrite("${icoPath.replaceAll('\\', '\\\\')}")
\$ico.Save(\$fs)
\$fs.Close()
\$img.Dispose()
''';
      final result = await Process.run(
        "powershell", ["-Command", script],
        runInShell: true,
      );
      if (result.exitCode == 0 && File(icoPath).existsSync()) return icoPath;
    } catch (_) {}
    return null;
  }
}
