import 'package:shared_preferences/shared_preferences.dart';

import 'archive_safety.dart';
import 'logger_service.dart';

enum DownloadLayout {
  server('服务端原目录'),
  metadata('游戏资料目录');

  const DownloadLayout(this.label);
  final String label;
  static const key = 'download_directory_layout';

  static Future<DownloadLayout> load() async =>
      (await SharedPreferences.getInstance()).getString(key) == metadata.name
      ? metadata
      : server;

  Future<void> save() => LoggerService().action('settings', 'download.layout', '保存下载目录规则', () async {
    if (!await (await SharedPreferences.getInstance()).setString(key, name)) {
      throw StateError('无法保存下载目录规则');
    }
  }, fields: {'layout': label});
}

String downloadComponent(String value, {String fallback = '_'}) {
  var name = value.trim().replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1f\x7f]'), '_');
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty) return fallback;
  if (RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
    caseSensitive: false,
  ).hasMatch(name)) {
    return '_$name';
  }
  return name;
}

String downloadRelativeTarget(
  DownloadLayout layout, {
  required String filename,
  required String company,
  required String game,
  String? libraryPath,
  bool insideGameFolder = false,
}) {
  final file = downloadComponent(
    filename.split(RegExp(r'[/\\]')).last,
    fallback: '_game',
  );
  final apk = file.toLowerCase().endsWith('.apk');
  if (layout == DownloadLayout.metadata) {
    return [
      downloadComponent(company, fallback: '_unknown'),
      downloadComponent(game, fallback: file),
      if (apk) file,
    ].join('/');
  }
  final parts = (libraryPath ?? '').replaceAll('\\', '/').split('/');
  final relative =
      parts.last == filename &&
      !parts.any((s) => s.isEmpty || s == '.' || s == '..' || s.contains(':'));
  final parents = relative
      ? parts.take(parts.length - 1).map((s) => downloadComponent(s)).toList()
      : <String>[];
  final stem = downloadComponent(
    file.replaceFirst(
      RegExp(r'(?:\.tar\.(?:gz|bz2|xz|zst)|\.[^.]+)$', caseSensitive: false),
      '',
    ),
    fallback: '_game',
  );
  if (apk ||
      parents.isEmpty ||
      (!insideGameFolder && parents.last.toLowerCase() != stem.toLowerCase())) {
    parents.add(apk ? file : stem);
  }
  return safeArchiveRelativePath(parents.join('/'));
}
