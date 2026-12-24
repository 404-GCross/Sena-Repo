import 'dart:io';

import '../../services/logger_service.dart';

class PendingImage {
  File? _preview;
  int _revision = 0;
  String? get path => _preview?.path;

  Future<void> stage(Directory temp, String extension, List<int> bytes) async {
    if (!RegExp(r'^\.(jpg|jpeg|png|gif|webp)$').hasMatch(extension)) {
      throw const FormatException('图片格式不支持');
    }
    final revision = ++_revision;
    final folder = await temp.createTemp('sena_image_');
    final file = File('${folder.path}/preview$extension');
    var adopted = false;
    try {
      await file.writeAsBytes(bytes, flush: true);
      if (revision != _revision) return;
      final previous = _preview;
      _preview = file;
      adopted = true;
      if (previous != null) await _remove(previous.parent);
    } finally {
      if (!adopted) await _remove(folder);
    }
  }

  Future<void> clear() async {
    ++_revision;
    final file = _preview;
    _preview = null;
    if (file != null) await _remove(file.parent);
  }

  Future<void> _remove(Directory folder) async {
    try {
      await folder.delete(recursive: true);
    } on FileSystemException {
      LoggerService().warn('无法清理编辑器的临时图片');
    }
  }
}
